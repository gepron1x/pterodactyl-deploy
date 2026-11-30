# Pterodactyl Deploy

Composite GitHub Action that uploads a plugin jar to a [Pterodactyl](https://pterodactyl.io/) server through the Client API. Works for any JVM plugin (Paper, Purpur, etc.), not just one project.

- Uploads through the Paper `plugins/update` folder by default, so a running server is never overwritten in place.
- Detects a first install and puts the jar directly into `plugins/`.
- Falls back between three Pterodactyl transports: signed upload URL, legacy multipart upload and raw `files/write`.
- Optional restart, SHA-1 skip and dry run.
- The same logic is a standalone bash script, so it also works locally or in other CI systems.

## Usage

```yaml
name: Deploy plugin

on:
  push:
    tags: ["v*"]
  workflow_dispatch:

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: "25"
          cache: gradle

      - run: ./gradlew build

      - uses: gepron1x/pterodactyl-deploy@v1
        with:
          panel-url: ${{ secrets.PTERODACTYL_URL }}
          api-key: ${{ secrets.PTERODACTYL_API_KEY }}
          server-id: ${{ secrets.PTERODACTYL_SERVER_ID }}
          file: build/libs/MyPlugin-*.jar
          plugin-name: MyPlugin
```

Pin the action to a full commit SHA if you want to be strict about supply chain security:

```yaml
- uses: gepron1x/pterodactyl-deploy@<commit-sha>
```

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `panel-url` | yes | | Panel base URL, for example `https://panel.example.com` |
| `api-key` | yes | | Client API key (`ptlc_...`) |
| `server-id` | yes | | Short UUID of the server |
| `file` | yes | | Path or glob to the jar. Must resolve to exactly one file |
| `plugin-name` | yes | | Plugin name from `plugin.yml` |
| `target` | no | `auto` | `auto`, `update` or `plugins` |
| `installed-jar` | no | | Existing jar name, if it does not start with the plugin name (for example `sonar-ui-1.0.jar`) |
| `plugins-dir` | no | `plugins` | Server plugins directory |
| `update-dir` | no | `<plugins-dir>/update` | Paper update directory |
| `target-name` | no | `<plugin-name>.jar` | File name at the destination |
| `upload-method` | no | `auto` | `auto`, `signed`, `legacy` or `write` |
| `restart` | no | `false` | Send a restart signal after upload |
| `skip-if-unchanged` | no | `false` | Skip when remote file has the same SHA-1 |
| `dry-run` | no | `false` | Resolve and print the plan, do not write |
| `verbose` | no | `false` | Print debug details |

## Outputs

| Output | Description |
| --- | --- |
| `deployed-file` | Path on the server, for example `/plugins/update/MyPlugin.jar` |
| `target` | Resolved target mode: `update` or `plugins` |
| `method` | Transport used: `signed`, `legacy`, `write`, `skipped` or `dry-run` |
| `restarted` | `true` when a restart signal was sent |
| `skipped` | `true` when the upload was skipped because the file was identical |

## Target modes

Paper applies a jar from `plugins/update` only to a plugin that is already present in `plugins/`. It matches by the plugin name from `plugin.yml`, not by the file name, so the deployed file can always be called `MyPlugin.jar`, even if the installed jar is `MyPlugin-1.0.0.jar`.

| Mode | Behaviour |
| --- | --- |
| `auto` | If `MyPlugin*.jar` exists in `plugins/`, upload to the update folder. Otherwise install directly into `plugins/`. |
| `update` | Always upload to the update folder. Fails if the plugin is not installed yet, because Paper would never apply it. Also removes stale `MyPlugin*.jar` files from the update folder. |
| `plugins` | Upload directly into `plugins/`. Used for the first install. If the plugin is already installed, the existing file name is reused; using a different name fails to avoid a duplicate plugin. |

A direct `plugins` upload overwrites a jar that the server may have open. That can break lazy class loading. Prefer `auto` or `update`; use `plugins` mainly for the first install.

## Pterodactyl API key

Create a Client API key under **Account → API Credentials**. For production, do not use your main account key: create a subuser that only has access to the target server and grant the minimum permissions:

- `file.read` — list directories, compare SHA-1;
- `file.create` — create files and the update directory;
- `file.update` — overwrite files;
- `file.delete` — remove stale files from the update folder;
- `control.restart` — only if you use `restart: true`.

Store the key as a GitHub secret. The action passes it through an environment variable and never prints it.

## API compatibility

Pterodactyl changed its file upload API over time. The action negotiates automatically:

1. **signed** — `GET /files/upload` returns a signed URL, then the file is `POST`ed there (newer panels).
2. **legacy** — `POST /files/upload?directory=...` with multipart form data (older 1.x panels).
3. **write** — `POST /files/write?file=...` with the raw jar body (works on every 1.x panel).

Use `upload-method` to force a specific transport when debugging.

## Local usage

The script only needs `bash`, `curl` and `jq`.

```bash
export PTERODACTYL_URL="https://panel.example.com"
export PTERODACTYL_API_KEY="ptlc_..."
export PTERODACTYL_SERVER_ID="5f095019"

./scripts/deploy-pterodactyl.sh \
  --file build/libs/MyPlugin-*.jar \
  --plugin-name MyPlugin \
  --dry-run

./scripts/deploy-pterodactyl.sh \
  --file build/libs/MyPlugin-*.jar \
  --plugin-name MyPlugin
```

Useful flags: `--target update`, `--restart`, `--skip-if-unchanged`, `--verbose`, `--help`.

Gradle example:

```kotlin
tasks.register<Exec>("deployPlugin") {
    dependsOn("build")
    commandLine(
        "bash", "scripts/deploy-pterodactyl.sh",
        "--file", "build/libs/MyPlugin-${project.version}.jar",
        "--plugin-name", "MyPlugin"
    )
}
```

Credentials come from the environment, so nothing secret lives in the repository.

## Releasing this action

Consumers reference a tag or a commit SHA. Keep a moving major tag so callers can use `@v1`:

```bash
git tag -a v1.0.0 -m "v1.0.0"
git tag -f v1 v1.0.0
git push origin v1.0.0
git push origin v1 --force
```

Breaking input or behaviour changes should go to `v2`.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| `Could not list 'plugins' ... (HTTP 403)` | The API key lacks `file.read`, or it belongs to a user without access to the server |
| `Could not list ... (HTTP 404)` | Wrong `server-id` or panel URL |
| `No installed 'MyPlugin' jar found ...` | First install with `target: update`; use `auto` or `plugins` |
| Upload fails with 401/403 | Key revoked, or missing `file.create` / `file.update` |
| Upload fails with 413 | Panel upload limit; try `upload-method: write` |
| Jar is uploaded but the server still runs the old version | Restart the server; the update folder is applied on startup |

## License

MIT
