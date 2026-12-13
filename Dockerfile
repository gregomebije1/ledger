# syntax=docker/dockerfile:1

# --- Stage 1: Build the Spring Boot JAR ---
FROM eclipse-temurin:21-jdk AS builder
WORKDIR /workspace

COPY pom.xml mvnw ./
COPY .mvn/ .mvn/
#RUN chmod +x mvnw && ./mvnw dependency:go-offline -B
RUN --mount=type=cache,target=/root/.m2 ./mvnw dependency:go-offline -B

COPY src/ ./src/
#RUN ./mvnw clean package -DskipTests -B
RUN --mount=type=cache,target=/root/.m2 ./mvnw package -DskipTests -B

# --- Stage 2: Run the JAR on a slim JRE ---
FROM eclipse-temurin:21-jre AS runtime
WORKDIR /app

# /app must be writable: the service writes app.log (logging.file.name)
RUN useradd --system --uid 999 app && chown app:app /app

COPY --from=builder --chown=app:app /workspace/target/*.jar /app/app.jar
RUN rm -f /app/app-plain.jar || true

USER app

# Small-footprint defaults. Measure with `docker stats` and adjust.
#  -Xmx256m               cap the heap
#  -XX:+UseSerialGC       lowest-overhead collector
#  -XX:TieredStopAtLevel=1 lighter JIT, faster start, less memory
ENV JAVA_TOOL_OPTIONS="-Xmx256m -XX:+UseSerialGC -XX:TieredStopAtLevel=1"

ENTRYPOINT ["java", "-jar", "/app/app.jar"]