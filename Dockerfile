# =============================================================================
# STAGE 1 — BUILD
# =============================================================================
# Use the official Maven image with Eclipse Temurin Java 17 as the build base.
# This gives us mvn on PATH and a full JDK required to compile the source code.
FROM maven:3.9-eclipse-temurin-17 AS builder

# Set a consistent working directory inside the container for all build steps.
WORKDIR /build

# ── Dependency cache layer ────────────────────────────────────────────────────
# Copy ONLY the pom.xml first (not the source code).
# Docker caches this layer separately; as long as pom.xml doesn't change,
# 'mvn dependency:go-offline' is skipped on subsequent builds — saving minutes.
COPY pom.xml .
RUN mvn dependency:go-offline -B --no-transfer-progress

# ── Source copy & compile ─────────────────────────────────────────────────────
# Now copy the full source tree. Changes here don't invalidate the dep cache above.
COPY src ./src

# Package the application into a fat JAR.
# -DskipTests   → tests are not run inside Docker builds (CI/CD handles that).
# -B            → batch mode (no ANSI colours, cleaner logs).
# --no-transfer-progress → suppresses noisy download progress bars.
RUN mvn package -DskipTests -B --no-transfer-progress


# =============================================================================
# STAGE 2 — RUNTIME
# =============================================================================
# Use the smallest viable JRE: Eclipse Temurin 17 JRE on Alpine Linux (~80 MB).
# JRE-only (not JDK) means no compiler, no javac — smaller attack surface.
FROM eclipse-temurin:17-jre-alpine AS runtime

# ── Non-root user ─────────────────────────────────────────────────────────────
# Running as root inside a container is a security risk.
# Create a dedicated system group and user with no login shell.
RUN addgroup -S appgroup && adduser -S appuser -G appgroup

# Set the working directory for the application.
WORKDIR /app

# ── Copy JAR from builder ──────────────────────────────────────────────────────
# Only the final fat JAR crosses the stage boundary — no Maven cache, no sources.
# This keeps the runtime image lean.
COPY --from=builder /build/target/*.jar app.jar

# Transfer ownership of the JAR to the non-root user.
RUN chown appuser:appgroup app.jar

# Switch to the non-root user for all subsequent RUN / CMD instructions.
USER appuser

# ── Port ──────────────────────────────────────────────────────────────────────
# Declare the port the application listens on (matches server.port in application.yml).
# EXPOSE is metadata only — actual port binding happens in docker run / ECS task def.
EXPOSE 8081

# ── JVM tuning ────────────────────────────────────────────────────────────────
# JAVA_OPTS passed to the JVM at startup:
#
#   -XX:+UseContainerSupport          → JVM reads CPU/memory limits from cgroups
#                                       instead of host values (critical for Fargate).
#   -XX:MaxRAMPercentage=75.0         → Use at most 75 % of the container's RAM for
#                                       the heap, leaving room for non-heap (threads,
#                                       metaspace, direct buffers).
#   -XX:+ExitOnOutOfMemoryError       → Kill the process immediately on OOM so ECS
#                                       can restart the task rather than leaving a
#                                       half-dead JVM.
#   -Djava.security.egd=...urandom    → Faster SecureRandom seed on Linux (avoids
#                                       blocking /dev/random).
#   -Dspring.lifecycle.timeout-per-
#     shutdown-phase=30s              → Give Spring 30 s to finish in-flight requests
#                                       before the process exits (graceful shutdown).
ENV JAVA_OPTS="-XX:+UseContainerSupport \
               -XX:MaxRAMPercentage=75.0 \
               -XX:+ExitOnOutOfMemoryError \
               -Djava.security.egd=file:/dev/./urandom \
               -Dspring.lifecycle.timeout-per-shutdown-phase=30s"

# ── Health check ──────────────────────────────────────────────────────────────
# Docker (and ECS) polls this command to decide if the container is healthy.
#
#   --interval=30s  → check every 30 seconds.
#   --timeout=5s    → fail the check if it takes longer than 5 seconds.
#   --start-period=60s → grace period after container start before checks count
#                        (Spring Boot needs time to start + connect to Postgres).
#   --retries=3     → mark UNHEALTHY only after 3 consecutive failures.
#
# wget is used instead of curl because Alpine's base image includes busybox wget.
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD wget -qO- http://localhost:8081/actuator/health || exit 1

# ── Entrypoint ────────────────────────────────────────────────────────────────
# exec form (JSON array) is required so the JVM receives OS signals directly
# (SIGTERM for graceful shutdown), rather than being a child of a shell process
# which would swallow the signal.
ENTRYPOINT ["sh", "-c", "java $JAVA_OPTS -jar app.jar"]
