# Pin the Liquibase CLI version used by local, CI, and production migration runs.
FROM liquibase/liquibase:4.33.0

# Use the mounted or copied repository as the runner's working directory.
WORKDIR /workspace

# Bundle migration changelogs, SQL files, and runtime configuration in the image.
COPY 01_ddl/ ./01_ddl/
COPY 02_dml/ ./02_dml/
COPY 03_dcl/ ./03_dcl/
COPY 04_tcl/ ./04_tcl/
COPY 05_rollbacks/ ./05_rollbacks/
COPY changelog/ ./changelog/
COPY liquibase.properties ./liquibase.properties

# Publish image metadata for deployment and container inspection.
LABEL maintainer="Somnguard"
LABEL description="Liquibase runner for Somnguard PostgreSQL database"
