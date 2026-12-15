#!/usr/bin/env bash
# Both CI lanes resolve the same pinned plugin. A missing marker must fail before the native build.
set -euo pipefail
: "${RUNNER_TEMP:?CI runner directory required}"
test "${GITHUB_ACTIONS:-}" = true
grep -Fxq 'kotlin = "2.5.0"' android/gradle/libs.versions.toml
grep -Fq '/gradle-9.9.4-bin.zip' android/gradle/wrapper/gradle-wrapper.properties
repo="$RUNNER_TEMP/vortx-compose-2.5.0"
mkdir -m 700 "$repo"
fetch() {
    local path="$1" digest="$2" base
    mkdir -p "$repo/${path%/*}"
    for base in https://maven-central.storage-download.googleapis.com/maven2 https://repo.maven.apache.org/maven2; do
        if curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time 30 \
            --retry 2 --retry-delay 2 "$base/$path" -o "$repo/$path"; then
            (cd "$repo" && printf '%s  %s\n' "$digest" "$path" | shasum -a 256 -c -) || return 1
            return 0
        fi
    done
    echo "::error::Cannot fetch pinned Compose file $path" >&2
    return 1
}

fetch org/jetbrains/kotlin/plugin/compose/org.jetbrains.kotlin.plugin.compose.gradle.plugin/2.5.0/org.jetbrains.kotlin.plugin.compose.gradle.plugin-2.5.0.pom \
    e3d070ebb7910452578628845974f3ae1d2106362ff8875b4f2509a141946ce9
plugin=org/jetbrains/kotlin/compose-compiler-gradle-plugin/2.5.0/compose-compiler-gradle-plugin-2.5.0
fetch "$plugin.pom" ea9cea121c2fd86b5bad62b73ceef932f7eaa11971f49aa38de444a67d7ace53
fetch "$plugin.module" 79ac80f92e657691d9aa840ecf2e0b0182ccad9bdad1f21d823a9d6f2e3cbc0d
fetch "$plugin-gradle96.jar" a552f954c37ab24436c5890438afddad07e854131f15e1cce8cae2225d51996d

# Restrict the runner-local repository to these two coordinates. Do not alter the project's settings file.
init="${GRADLE_USER_HOME:-$HOME/.gradle}/init.d"
mkdir -p "$init"
cat > "$init/vortx-compose.init.gradle" <<'GRADLE'
beforeSettings { settings ->
    // A shared runner can hit Central's HTTP 429 during plugin or library resolution.
    // Keep Google Android first and the regular Central endpoint as the fallback for mirror misses.
    [settings.pluginManagement.repositories, settings.dependencyResolutionManagement.repositories].each { repos ->
        repos.google()
        repos.maven {
            name = "CentralMirror"
            url = "https://maven-central.storage-download.googleapis.com/maven2/"
        }
    }
    settings.pluginManagement.repositories {
        exclusiveContent {
            forRepository {
                maven { url = new File(System.getenv("RUNNER_TEMP"), "vortx-compose-2.5.0").toURI() }
            }
            filter {
                includeVersion("org.jetbrains.kotlin.plugin.compose", "org.jetbrains.kotlin.plugin.compose.gradle.plugin", "2.5.0")
                includeVersion("org.jetbrains.kotlin", "compose-compiler-gradle-plugin", "2.5.0")
            }
        }
    }
}
GRADLE
