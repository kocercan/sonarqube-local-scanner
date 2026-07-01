# SonarQube Local Scanner Script

A simple, all-in-one bash script to run local SonarQube code scans using Docker/Podman containers.

## Features

- Auto-detects Docker or Podman engine
- Reuses existing SonarQube container if already running
- Generates analysis tokens automatically
- Shows comprehensive results directly in terminal:
  - Quality Gate status
  - Project summary (LOC, complexity, coverage, duplication)
  - Bugs, vulnerabilities, code smells
  - Security hotspots

## Prerequisites

- `docker` or `podman`
- `curl`
- `python3` (for JSON parsing)

## Usage

1. Copy both `sonar.sh` and `sonar-project.properties` to your project directory or somewhere in your PATH
2. Make the script executable:
   ```bash
   chmod +x sonar.sh
   ```
3. Run the scan:
   ```bash
   # Scan current directory
   ./sonar.sh

   # Scan specific directory
   ./sonar.sh /path/to/your/project
   ```

## Default Configuration

- SonarQube container name: `local-sonarqube`
- Network name: `sonar-network`
- Port: `9000`
- Default admin password: `LocalAdmin123!` (you can change this in the script)
- SonarQube image: `sonarqube:community`
- Scanner image: `sonarsource/sonar-scanner-cli`

## Accessing SonarQube UI

After starting SonarQube, you can access the UI at:
- URL: `http://localhost:9000`
- Username: `admin`
- Password: `LocalAdmin123!` (or your custom password)

## Stopping SonarQube

When you're done, you can stop and remove the SonarQube container and network:
```bash
# With Docker
docker rm -f local-sonarqube
docker network rm sonar-network

# With Podman
podman rm -f local-sonarqube
podman network rm sonar-network
```

## Customization

You can customize the `sonar-project.properties` file to adjust:
- `sonar.sources`: Which directories to scan
- `sonar.exclusions`: Which files/directories to ignore
- `sonar.language`: Language-specific settings (optional)
- And more... (see SonarQube documentation for all options)

## License

MIT
