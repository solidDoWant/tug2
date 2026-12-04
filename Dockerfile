# This produces a container with the Insurgency server already installed. This prevents installation from occuring on every single startup. The tradeoff is a much
# larger (10 GB) container image with copyrighted content, which can't be pushed to public repos (e.g. ghcr.io, dockerhub)

# This produces a Linux container image with the native Linux version of the Insurgency server.
# Plugins and mods must be the Linux versions.

ARG SERVER_RUNNER_IMAGE_NAME=ghcr.io/soliddowant/server-runner:latest

# Versions are GitHub release tags (1.12.0.7259); the tarballs inside are named with "-git" in place
# of the last dot (1.12.0-git7259), which the download steps derive. *_DIGEST is the sha256 of the
# Linux tarball. Renovate updates it with the version, from the digest GitHub publishes for the
# release asset (the custom.alliedmodders datasource in .github/renovate.json5).
# renovate: datasource=custom.alliedmodders depName=alliedmodders/metamod-source versioning=loose
ARG METAMOD_VERSION=1.12.0.1230
ARG METAMOD_DIGEST=22dab1bbd312025e700dd526f136e2f6e3efcda6fcf6c1b66c0319488f513882
# Keep in sync with .devcontainer/Dockerfile (Renovate updates both in one PR).
# renovate: datasource=custom.alliedmodders depName=alliedmodders/sourcemod versioning=loose
ARG SOURCEMOD_VERSION=1.12.0.7264
ARG SOURCEMOD_DIGEST=9dcc70fe9aabed71ec75821d40ebab4bb1b81f1dc8df49e82d1e5f53c051e5a7

# Third-party plugin sources fetched from GitHub by commit.
# renovate: datasource=git-refs depName=NullifidianSF/insurgency_public branch=main
ARG INSURGENCY_PUBLIC_COMMIT=b7c334350eb3cb8505c79b0a81b8738efb03b29f
# renovate: datasource=git-refs depName=thecannons/Insurgency-dy-sourcemod branch=master
ARG INSURGENCY_DY_SOURCEMOD_COMMIT=594f5d321010da16cc0ad78478921af4d80cfa80

FROM ghcr.io/gameservermanagers/steamcmd:ubuntu-24.04@sha256:56b234bcdbe889dd178d5fdd3b33ac1e8b5f14e1fc6d397fa1cbb386012f8033 AS gameserver-builder

RUN \
    # Persist the depot manifest cache and in-progress download chunks across builds so an
    # interrupted/failed `app_update` (e.g. the 0x202 out-of-disk case) resumes instead of
    # re-fetching from zero on the next build. Note: a fully successful install clears
    # `downloading`, so this speeds up resumes, not clean cache-miss rebuilds.
    --mount=type=cache,id=steam-depotcache,target=/root/.local/share/Steam/depotcache,sharing=locked \
    --mount=type=cache,id=steam-downloading,target=/opt/insurgency-server/steamapps/downloading,sharing=locked \
    # Install the game files (Linux i386 version)
    mkdir -p /opt/insurgency-server && \
    # For some reason, all of a sudden steamcmd needs to initialize prior to installing the game files, rather than doing it all in one shot.
    # Without this, it fails with "ERROR! Failed to install app '237410' (Missing configuration)".
    steamcmd +login anonymous +quit && \
    # Note: error message "Error! App '237410' state is 0x202 after update job." means not enough disk space.
    steamcmd +force_install_dir /opt/insurgency-server +login anonymous +app_update 237410 validate +quit && \
    # Link console.log to /opt/insurgency-server/run/console.log to allow it to be stored on another filesystem (like a memory-backed filesystem)
    # This will keep it from filling up the disk, and not wear out the drive with constant writes.
    ln -s /opt/insurgency-server/run/console.log /opt/insurgency-server/insurgency/console.log && \
    # Remove files for other platforms (keep Linux files)
    rm -rf /opt/insurgency-server/srcds{_osx,osx64,_run,_64.exe,.exe} && \
    find /opt/insurgency-server/ \( -name '*.dylib' -or -name 'osx64' -or -name '*.dll' \) -delete && \
    # Remove the joystick config file to reduce logging noise
    rm -f /opt/insurgency-server/insurgency/cfg/joystick.cfg

# This is a trick to get the /opt/insurgency-server directory in the gameserver stage owned by 1000:1000.
# By copying this empty directory with `chown=1000:1000` to /opt/insurgency-server, the following copies
# to /opt/insurgency-server do not modify the directory owner. This allows the server to run at 1000:1000
# without having the ability to overwrite existing files (such as libraries loaded with `dlopen`).
RUN mkdir /empty-directory

FROM ghcr.io/gameservermanagers/steamcmd:ubuntu-24.04@sha256:56b234bcdbe889dd178d5fdd3b33ac1e8b5f14e1fc6d397fa1cbb386012f8033 AS gameserver-mods-base

RUN \
    # Install curl and unzip for downloading mods
    apt update && \
    DEBIAN_FRONTEND=noninteractive apt install --no-install-recommends -y curl ca-certificates unzip && \
    rm -rf /var/lib/apt/lists/*

RUN mkdir /insurgency

# Example mod download:
#
# FROM gameserver-mods-base AS gameserver-mods-someplugin
#
# RUN \
#    mkdir -p /plugins/someplugin && \
#    curl -fsSL -o /insurgency/addons/someplugin.so https://example.com/someplugin.so && \
#    curl -fsSL -o /insurgency/addons/someplugin/someplugin.txt https://example.com/someplugin.txt

FROM gameserver-mods-base AS gameserver-mods-metamod

# MetaMod Source (Linux version)
ARG METAMOD_VERSION
ARG METAMOD_DIGEST
RUN \
    curl -fsSL -o /tmp/mmsource.tar.gz "https://github.com/alliedmodders/metamod-source/releases/download/${METAMOD_VERSION}/mmsource-${METAMOD_VERSION%.*}-git${METAMOD_VERSION##*.}-linux.tar.gz" && \
    echo "${METAMOD_DIGEST}  /tmp/mmsource.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/mmsource.tar.gz -C /insurgency && \
    rm /tmp/mmsource.tar.gz && \
    # Remove extra files
    rm -rf /insurgency/addons/metamod_x64.vdf && \
    rm -rf /insurgency/addons/metamod/{README.txt,metaplugins.ini} && \
    rm -rf /insurgency/addons/metamod/bin/win64 && \
    find /insurgency/addons/metamod/bin -name 'metamod.2.*.so' -not -name 'metamod.2.insurgency.so' -delete && \
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -name '*.so' -exec chmod 755 {} \; && \
    # Create metamod.vdf to enable MetaMod (32-bit)
    printf '"Plugin"\n{\n\t"file"\t"addons/metamod/bin/server"\n}\n' > /insurgency/addons/metamod.vdf && \
    chmod 644 /insurgency/addons/metamod.vdf

# Build SourceMod extensions
FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db AS sourcemod-extensions-ripext

# renovate: datasource=github-release-attachments depName=ErikMinekus/sm-ripext
ARG RIPEXT_VERSION=1.3.2
ARG RIPEXT_DIGEST=c3afa6173b2d5210110e139b00cfb03f04c5615f44840d83be46aa60fc497624

RUN \
    apt update && \
    DEBIAN_FRONTEND=noninteractive apt install --no-install-recommends -y \
        curl ca-certificates unzip

# Download and extract ripext extensions
RUN \
    mkdir /insurgency && \
    curl -fsSL -o /tmp/ripext.zip https://github.com/ErikMinekus/sm-ripext/releases/download/${RIPEXT_VERSION}/sm-ripext-${RIPEXT_VERSION}-linux.zip && \
    echo "${RIPEXT_DIGEST}  /tmp/ripext.zip" | sha256sum -c - && \
    unzip -q /tmp/ripext.zip -d /insurgency && \
    rm /tmp/ripext.zip && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -name '*.so' -exec chmod 755 {} \;

FROM gameserver-mods-base AS gameserver-mods-sourcemod

# SourceMod (Linux version)
ARG SOURCEMOD_VERSION
ARG SOURCEMOD_DIGEST
RUN \
    --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    --mount=from=sourcemod-extensions-ripext,target=/plugin-extensions/ripext \
    curl -fsSL -o /tmp/sourcemod.tar.gz "https://github.com/alliedmodders/sourcemod/releases/download/${SOURCEMOD_VERSION}/sourcemod-${SOURCEMOD_VERSION%.*}-git${SOURCEMOD_VERSION##*.}-linux.tar.gz" && \
    echo "${SOURCEMOD_DIGEST}  /tmp/sourcemod.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/sourcemod.tar.gz -C /insurgency && \
    rm /tmp/sourcemod.tar.gz && \
    # Disable auto updates
    sed -i 's/^\(.*"DisableAutoUpdate"[[:space:]]*\)"no"/\1"yes"/' /insurgency/addons/sourcemod/configs/core.cfg && \
    # Copy in the sourcemod extensions
    cp -r /plugin-extensions/ripext/insurgency / && \
    # Remove extra files
    rm -rf /insurgency/addons/sourcemod/*.txt && \
    rm -rf /insurgency/sourcemod/bin/x64 && \
    find /insurgency/addons/sourcemod/bin -name 'sourcemod.2.*.so' -not -name 'sourcemod.2.insurgency.so' -delete && \
    rm -rf /insurgency/addons/sourcemod/extensions/x64 && \
    find /insurgency/addons/sourcemod/extensions -name 'game.*.ext.2.*.so' -not -name 'game.insurgency.ext.2.insurgency.so' -delete && \
    find /insurgency/addons/sourcemod/extensions -name 'sdkhooks.ext.2.*.so' -not -name 'sdkhooks.ext.2.insurgency.so' -delete && \
    find /insurgency/addons/sourcemod/extensions -name 'sdktools.ext.2.*.so' -not -name 'sdktools.ext.2.insurgency.so' -delete && \
    rm -rf /insurgency/addons/sourcemod/gamedata/{sm-tf2.games.txt,sm-cstrike.games} && \
    find /insurgency/addons/sourcemod/gamedata -name 'engine.*.txt' -not -name 'engine.insurgency.txt' -delete && \
    find /insurgency/addons/sourcemod/gamedata -name 'game.*.txt' -not -name 'game.insurgency.txt' -delete && \
    rm -rf /insurgency/addons/sourcemod/logs && \
    rm -rf /insurgency/addons/sourcemod/plugins/nextmap.smx && \
    rm -rf /insurgency/addons/sourcemod/scripting && \
    find /insurgency/addons/sourcemod/translations -name 'nextmap.phrases.txt' -delete && \
    # Copy in the modified, idempotent SQL scripts
    cp -r /plugin-source/configs/sql-init-scripts/pgsql/create_admins.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/create_admins.sql && \
    cp -r /plugin-source/configs/sql-init-scripts/pgsql/clientprefs-pgsql.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/clientprefs-pgsql.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \; && \
    find /insurgency -type f -name '*.so' -exec chmod 755 {} \;

# This target is used to compile SourceMod plugins.
FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db AS sourcemod-plugins-base

# Download SourceMod for the compiler
ARG SOURCEMOD_VERSION
ARG SOURCEMOD_DIGEST
RUN \
    dpkg --add-architecture i386 && \
    apt update && \
    DEBIAN_FRONTEND=noninteractive apt install --no-install-recommends -y \
        # Used for downloading resources
        curl ca-certificates \
        # Needed by the SourceMod compiler
        libc6:i386 lib32stdc++6 && \
    rm -rf /var/lib/apt/lists/* && \
    mkdir -p /sourcemod && \
    # Same tarball as the one the server ships (gameserver-mods-sourcemod), so the compiler and the
    # runtime cannot drift apart.
    curl -fsSL -o /tmp/sourcemod.tar.gz "https://github.com/alliedmodders/sourcemod/releases/download/${SOURCEMOD_VERSION}/sourcemod-${SOURCEMOD_VERSION%.*}-git${SOURCEMOD_VERSION##*.}-linux.tar.gz" && \
    echo "${SOURCEMOD_DIGEST}  /tmp/sourcemod.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/sourcemod.tar.gz -C /sourcemod && \
    rm /tmp/sourcemod.tar.gz && \
    # Create output dirs
    mkdir -p /insurgency/addons/sourcemod/plugins/disabled /insurgency/cfg

FROM sourcemod-plugins-base AS sourcemod-plugins-marquis-fix

ARG INSURGENCY_PUBLIC_COMMIT

# Build the marquis map fix plugin
RUN \
    mkdir /plugin-source && \
    curl -fsSL -o /plugin-source/marquis_fix.sp https://raw.githubusercontent.com/NullifidianSF/insurgency_public/${INSURGENCY_PUBLIC_COMMIT}/addons/sourcemod/scripting/marquis_fix.sp && \
    /sourcemod/addons/sourcemod/scripting/spcomp /plugin-source/marquis_fix.sp -o /insurgency/addons/sourcemod/plugins/disabled/marquis_fix.smx && \
    rm -rf /plugin-source && \
    # Create a config file to only load this plugin when the marquis map is running
    echo "sm plugins load disabled/marquis_fix.smx"  > /insurgency/cfg/server_marquis.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-citadel-coop-spawn-fix

ARG INSURGENCY_PUBLIC_COMMIT

# Build the citadel coop spawn fix plugin
RUN \
    mkdir /plugin-source && \
    curl -fsSL -o /plugin-source/citadel_coop_spawn_fix.sp https://raw.githubusercontent.com/NullifidianSF/insurgency_public/${INSURGENCY_PUBLIC_COMMIT}/addons/sourcemod/scripting/citadel_coop_spawn_fix.sp && \
    /sourcemod/addons/sourcemod/scripting/spcomp /plugin-source/citadel_coop_spawn_fix.sp -o /insurgency/addons/sourcemod/plugins/disabled/citadel_coop_spawn_fix.smx && \
    rm -rf /plugin-source && \
    # Create a config file to only load this plugin when the citadel_coop map is running
    echo "sm plugins load disabled/citadel_coop_spawn_fix.smx"  > /insurgency/cfg/server_citadel_coop.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-counterattack-countdown

# Build the counter attack countdown plugin
# Built from the VENDORED copy in this repo, not curl'd from upstream any more. Upstream had no
# gamemode gate, so the countdown announced a checkpoint counterattack in hunt too - the file header
# records the upstream URL and the commit it was forked at. Re-fetching would silently undo the fix.
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp /plugin-source/scripting/ca_countdown.sp -i /plugin-source/scripting/include -o /insurgency/addons/sourcemod/plugins/ca_countdown.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-bot-names

ARG INSURGENCY_DY_SOURCEMOD_COMMIT

# Build the bot name plugin
RUN \
    mkdir -p /plugin-source /insurgency/addons/sourcemod/configs/botnames && \
    curl -fsSL -o /plugin-source/bot_names.sp https://raw.githubusercontent.com/thecannons/Insurgency-dy-sourcemod/${INSURGENCY_DY_SOURCEMOD_COMMIT}/scripting/botnames.sp && \
    curl -fsSL -o /insurgency/addons/sourcemod/configs/botnames/arabic.txt https://raw.githubusercontent.com/thecannons/Insurgency-dy-sourcemod/${INSURGENCY_DY_SOURCEMOD_COMMIT}/configs/botnames/arabic.txt && \
    curl -fsSL -o /insurgency/addons/sourcemod/configs/botnames/default.txt https://raw.githubusercontent.com/thecannons/Insurgency-dy-sourcemod/${INSURGENCY_DY_SOURCEMOD_COMMIT}/configs/botnames/default.txt && \
    curl -fsSL -o /insurgency/addons/sourcemod/configs/botnames/pashto.txt https://raw.githubusercontent.com/thecannons/Insurgency-dy-sourcemod/${INSURGENCY_DY_SOURCEMOD_COMMIT}/configs/botnames/pashto.txt && \
    /sourcemod/addons/sourcemod/scripting/spcomp /plugin-source/bot_names.sp -o /insurgency/addons/sourcemod/plugins/bot_names.smx && \
    rm -rf /plugin-source && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-firesupport

# Build the fire support plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include --warning=203 /plugin-source/scripting/FireSupport.sp -o /insurgency/addons/sourcemod/plugins/FireSupport.smx && \
    mkdir -p /insurgency/addons/sourcemod/translations && \
    cp /plugin-source/translations/firesupport.phrases.txt /insurgency/addons/sourcemod/translations/ && \
    mkdir -p /insurgency/addons/sourcemod/configs && \
    cp /plugin-source/configs/firesupport.cfg /insurgency/addons/sourcemod/configs/ && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/firesupport.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/firesupport.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-databasemigrator

# Build the database migration plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/DatabaseMigrator.sp -o /insurgency/addons/sourcemod/plugins/DatabaseMigrator.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs && \
    cp /plugin-source/configs/database-migrations.cfg /insurgency/addons/sourcemod/configs/ && \
    # Grants for the Discord bot's read-only SQL role; not tied to any one plugin
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/discord_bot_grants.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/discord_bot_grants.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-loadoutsaver

# Build the loadout saver plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/LoadoutSaver.sp -o /insurgency/addons/sourcemod/plugins/LoadoutSaver.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/loadout_saver.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/loadout_saver.sql && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/plugin.loadoutsaver.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-loadoutsaver-slots

# Build the all-slots variant of the loadout saver. Registers the same commands as LoadoutSaver and
# must never be deployed alongside it. Both servers run this one; the original stage is kept for
# rolling back.
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/LoadoutSaverSlots.sp -o /insurgency/addons/sourcemod/plugins/LoadoutSaverSlots.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/loadout_saver_slots.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/loadout_saver_slots.sql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/loadout_saver_slots_theater_replacements.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/loadout_saver_slots_theater_replacements.sql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/loadout_saver_slots_import_legacy.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/loadout_saver_slots_import_legacy.sql && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/plugin.loadoutsaverslots.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-restrictedarea

# Build the restricted area removal plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include /plugin-source/scripting/restrictedarea.sp -o /insurgency/addons/sourcemod/plugins/restrictedarea.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-bot-flashlights

# Build the bot flashlight plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/bot_flashlights.sp -o /insurgency/addons/sourcemod/plugins/bot_flashlights.smx && \
    mkdir -p /insurgency/cfg && \
    touch /insurgency/cfg/plugin.bot_flashlights.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-teamflash

# Build the teamflash plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_teamflash.sp -o /insurgency/addons/sourcemod/plugins/gg2_teamflash.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-punitive-persistence

# Build the punitive persistence plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/punitive_persistence.sp -o /insurgency/addons/sourcemod/plugins/punitive_persistence.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/punitive_persistence.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/punitive_persistence.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-map-logger

# Build the map logger plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/map_logger.sp -o /insurgency/addons/sourcemod/plugins/map_logger.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/map_logger.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/map_logger.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-weapon-spam

# Build the gg2_weapon_spam plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_weapon_spam.sp -o /insurgency/addons/sourcemod/plugins/gg2_weapon_spam.smx && \
    mkdir -p /insurgency/addons/sourcemod/translations && \
    cp /plugin-source/translations/tug.phrases.txt /insurgency/addons/sourcemod/translations/ && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-admin-logger

# Build the gg2_admin_logger plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_admin_logger.sp -o /insurgency/addons/sourcemod/plugins/gg2_admin_logger.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-fastdl

# Advertises the fastdl content to clients. The list is fetched from the fastdl host at runtime
# rather than baked in, so this needs ripext for HTTP + JSON. See the plugin header for why.
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    --mount=from=sourcemod-extensions-ripext,source=/insurgency/addons/sourcemod/scripting/include,target=/ripext-include \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include --include=/ripext-include /plugin-source/scripting/gg2_fastdl.sp -o /insurgency/addons/sourcemod/plugins/gg2_fastdl.smx && \
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-theater-items

# Build the theater item name/id lookup. Provides natives for other plugins, so it must be present
# wherever a consumer is - LoadoutSaverSlots on both servers, plus gg2_heavy_ammo and gg2_easter_eggs
# on test.
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_theater_items.sp -o /insurgency/addons/sourcemod/plugins/gg2_theater_items.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-heavy-ammo

# Build the heavy .50 ammunition plugin. Test-only: the Mk 211 and API rounds it drives are defined
# in the test server's theater, and the M107 they belong to is not granted to any class on main.
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_heavy_ammo.sp -o /insurgency/addons/sourcemod/plugins/gg2_heavy_ammo.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs && \
    cp /plugin-source/configs/heavyammo.cfg /insurgency/addons/sourcemod/configs/ && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/plugin.heavyammo.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-burn

# Build the gg2_burn plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_burn.sp -o /insurgency/addons/sourcemod/plugins/gg2_burn.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-cache-protect

# Build the gg2_cache_protect plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_cache_protect.sp -o /insurgency/addons/sourcemod/plugins/gg2_cache_protect.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-connection-tracker

# Build the gg2_connection_tracker plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_connection_tracker.sp -o /insurgency/addons/sourcemod/plugins/gg2_connection_tracker.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_connection_tracker.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/gg2_connection_tracker.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-damage

# Build the gg2_damage plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_damage.sp -o /insurgency/addons/sourcemod/plugins/gg2_damage.smx && \
    mkdir -p /insurgency/addons/sourcemod/translations && \
    cp /plugin-source/translations/tug.phrases.txt /insurgency/addons/sourcemod/translations/ && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/gg2_damage.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-bomber

# Build the gg2_bomber plugin. Its voice lines reach clients through fastdl; the server gets its own
# copy of the same files so it can resolve the sounds it precaches.
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    --mount=type=bind,source=./fastdl/src/sound/gg2_bomber,target=/sound-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_bomber.sp -o /insurgency/addons/sourcemod/plugins/gg2_bomber.smx && \
    mkdir -p /insurgency/sound/gg2_bomber && \
    cp /sound-source/*.ogg /insurgency/sound/gg2_bomber/ && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/gg2_bomber.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-easter-eggs

# Build the gg2_easter_eggs plugin. Like gg2_bomber, its sounds reach clients through fastdl and the
# server gets its own copy so it can resolve what it precaches.
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    --mount=type=bind,source=./fastdl/src/sound/gg2_easter_eggs,target=/sound-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_easter_eggs.sp -o /insurgency/addons/sourcemod/plugins/gg2_easter_eggs.smx && \
    mkdir -p /insurgency/sound/gg2_easter_eggs && \
    cp /sound-source/*.ogg /insurgency/sound/gg2_easter_eggs/ && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/gg2_easter_eggs.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-discord

# Build the gg2_discord plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    --mount=from=sourcemod-extensions-ripext,source=/insurgency/addons/sourcemod/scripting/include,target=/ripext-include \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include --include=/ripext-include /plugin-source/scripting/gg2_discord.sp -o /insurgency/addons/sourcemod/plugins/gg2_discord.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs && \
    cp /plugin-source/configs/discord.cfg /insurgency/addons/sourcemod/configs/ && \
    cp /plugin-source/configs/mapnames.cfg /insurgency/addons/sourcemod/configs/ && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-forceauthorize

# Build the gg2_forceauthorize plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_forceauthorize.sp -o /insurgency/addons/sourcemod/plugins/gg2_forceauthorize.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-forceretry

# Build the gg2_forceretry plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_forceretry.sp -o /insurgency/addons/sourcemod/plugins/gg2_forceretry.smx && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/gg2_forceretry.cfg && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_forceretry.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/gg2_forceretry.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-fuckyeah

# Build the gg2_fuckyeah plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_fuckyeah.sp -o /insurgency/addons/sourcemod/plugins/gg2_fuckyeah.smx && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/fuckyeah.cfg && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_fuckyeah.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/ && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-hostname-rounds

# Build the gg2_hostname_rounds plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_hostname_rounds.sp -o /insurgency/addons/sourcemod/plugins/gg2_hostname_rounds.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-insurgency

# Build the gg2_insurgency plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_insurgency.sp -o /insurgency/addons/sourcemod/plugins/gg2_insurgency.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-kill-entities

# Build the gg2_kill_entities plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_kill_entities.sp -o /insurgency/addons/sourcemod/plugins/gg2_kill_entities.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-bot-smoke-suppress

# Build the gg2_bot_smoke_suppress plugin. Needs gamedata/tug2.games.txt for the NextBot vision
# signatures; the COPY below already brings the whole gamedata directory in.
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_bot_smoke_suppress.sp -o /insurgency/addons/sourcemod/plugins/gg2_bot_smoke_suppress.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_bot_smoke_suppress.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/ && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-map-changeups

# Build the gg2_map_changeups plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_map_changeups.sp -o /insurgency/addons/sourcemod/plugins/gg2_map_changeups.smx && \
    # Create required config file
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/map_changeups.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-medic-tracker

# Build the gg2_medic_tracker plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include /plugin-source/scripting/gg2_medic_tracker.sp -o /insurgency/addons/sourcemod/plugins/gg2_medic_tracker.smx && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/gg2_medic_tracker.cfg && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_medic_tracker.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/gg2_medic_tracker.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-messages

# Build the gg2_messages plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include /plugin-source/scripting/gg2_messages.sp -o /insurgency/addons/sourcemod/plugins/gg2_messages.smx && \
    mkdir -p /insurgency/addons/sourcemod/translations && \
    cp /plugin-source/translations/tug.phrases.txt /insurgency/addons/sourcemod/translations/ && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_messages.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/gg2_messages.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-mstats2

# Build the gg2_mstats2 plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_mstats2.sp -o /insurgency/addons/sourcemod/plugins/gg2_mstats2.smx && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/gg2_mstats2.cfg && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_mstats2.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/gg2_mstats2.sql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_mstats2_shots.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/gg2_mstats2_shots.sql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_mstats2_history.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/gg2_mstats2_history.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-stats2

# Build gg2_stats2, the stats v2 recorder (issue #44), and gg2_trace, which writes each round's trace for
# insurgency-mapgen (issue #113; the trace-uploader sidecar uploads them), and ship gg2_stats2's schema
# files: stats_*.sql for the
# stats database and player_connections.sql for punitive-persistence. They are only applied on servers
# whose database-migrations.cfg lists them; the plugin records nothing until the stats tables exist.
# This repo's own localisation goes in too (clients get it through fastdl): the server never shows it,
# but gg2_stats2 reads resource/ui/*english*.txt to record items' English names (localised_names).
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    --mount=type=bind,source=./fastdl/src/localization,target=/localization-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_stats2.sp -o /insurgency/addons/sourcemod/plugins/gg2_stats2.smx && \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_trace.sp -o /insurgency/addons/sourcemod/plugins/gg2_trace.smx && \
    mkdir -p /insurgency/resource/ui && \
    cp /localization-source/*.txt /insurgency/resource/ui/ && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/stats_*.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/ && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/player_connections.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/ && \
    cp /plugin-source/configs/gg2_stats2_cvars.txt /insurgency/addons/sourcemod/configs/ && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-playlist-hax

# Build the gg2_playlist_hax plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_playlist_hax.sp -o /insurgency/addons/sourcemod/plugins/gg2_playlist_hax.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-hint

# Build the gg2_hint plugin: shares the hint-text box between the plugins that write to it
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_hint.sp -o /insurgency/addons/sourcemod/plugins/gg2_hint.smx && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/gg2_hint.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-show-health-simp

# Build the gg2_show_health_simp plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_show_health_simp.sp -o /insurgency/addons/sourcemod/plugins/gg2_show_health_simp.smx && \
    mkdir -p /insurgency/cfg && \
    touch /insurgency/cfg/gg2_show_health.cfg && \
    mkdir -p /insurgency/addons/sourcemod/translations && \
    cp /plugin-source/translations/showhealth.phrases.txt /insurgency/addons/sourcemod/translations && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-spectalk

# Build the gg2_spectalk plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_spectalk.sp -o /insurgency/addons/sourcemod/plugins/gg2_spectalk.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-spectator

# Build the gg2_spectator plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_spectator.sp -o /insurgency/addons/sourcemod/plugins/gg2_spectator.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-strip-entities

# Build the gg2_strip_entities plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_strip_entities.sp -o /insurgency/addons/sourcemod/plugins/gg2_strip_entities.smx && \
    mkdir -p /insurgency/addons/sourcemod/configs && \
    cp /plugin-source/configs/gg2_strip_entities.cfg /insurgency/addons/sourcemod/configs/gg2_strip_entities.cfg && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-supply

# Build the gg2_supply plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_supply.sp -o /insurgency/addons/sourcemod/plugins/gg2_supply.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-teamkill

# Build the gg2_teamkill plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_teamkill.sp -o /insurgency/addons/sourcemod/plugins/gg2_teamkill.smx && \
    mkdir -p /insurgency/cfg/sourcemod && \
    touch /insurgency/cfg/sourcemod/gg2_teamkill.cfg && \
    mkdir -p /insurgency/addons/sourcemod/translations && \
    cp /plugin-source/translations/tug.phrases.txt /insurgency/addons/sourcemod/translations/ && \
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/gg2_teamkill.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/gg2_teamkill.sql && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

FROM sourcemod-plugins-base AS sourcemod-plugins-gg2-votekick-immunity

# Build the gg2_votekick_immunity plugin
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod/scripting,target=/plugin-source/scripting \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/gg2_votekick_immunity.sp -o /insurgency/addons/sourcemod/plugins/gg2_votekick_immunity.smx && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

# Medic, respawns, stat tracking, bot respawns, dynamic difficulty adjustment, name role prefixes, dependency on inslib
FROM sourcemod-plugins-base AS sourcemod-plugins-bm2-respawn

# Build the "everything else" plugins
COPY plugins/sourcemod/gamedata/ /insurgency/addons/sourcemod/gamedata/
RUN --mount=type=bind,source=./plugins/sourcemod,target=/plugin-source \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/bm2_respawn.sp -o /insurgency/addons/sourcemod/plugins/bm2_respawn.smx && \
    mkdir -p /insurgency/addons/sourcemod/translations && \
    cp /plugin-source/translations/nearest_player.phrases.txt /plugin-source/translations/respawn.phrases.txt /plugin-source/translations/tug.phrases.txt /insurgency/addons/sourcemod/translations && \
    /sourcemod/addons/sourcemod/scripting/spcomp --include=/plugin-source/scripting/include  /plugin-source/scripting/d_dy_pull_rag.sp -o /insurgency/addons/sourcemod/plugins/d_dy_pull_rag.smx && \
    # Only needed where sm_pullrag_allow_choice is on; harmless elsewhere.
    mkdir -p /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql && \
    cp /plugin-source/configs/sql-init-scripts/pgsql/d_dy_pull_rag.sql /insurgency/addons/sourcemod/configs/sql-init-scripts/pgsql/ && \
    # Fixup file permissions
    find /insurgency -type d -exec chmod 755 {} \; && \
    find /insurgency -type f -exec chmod 644 {} \;

# Dumb workaround for docker limitation where you can't copy from an image specified by a build arg
FROM ${SERVER_RUNNER_IMAGE_NAME} AS server-runner


FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db AS gameserver

RUN \
    dpkg --add-architecture i386 && \
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y \
    ca-certificates \
    lib32gcc-s1 \
    lib32stdc++6 \
    zlib1g:i386 && \
    rm -rf /var/lib/apt/lists/*

# Copy the game server files
COPY --from=gameserver-builder --chown=1000:1000 /empty-directory /opt/insurgency-server
COPY --from=gameserver-builder /opt/insurgency-server/ /opt/insurgency-server/

# Copy the tool used for providing env vars as args
# If this errors, verify that the server-runner image was built.
COPY --from=server-runner /server-runner /usr/bin/server-runner

# Copy in plugins
COPY --from=gameserver-mods-metamod --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=gameserver-mods-sourcemod --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# TODO symlink this or configure source mod to write this elsewhere
COPY --from=gameserver-builder --chown=1000:1000 --chmod=755 /empty-directory /opt/insurgency-server/insurgency/addons/sourcemod/logs
# gg2_trace's spool (issue #113), shared with the trace-uploader sidecar through a volume. Made here,
# owned by the server's user, so a fresh named volume mounted on it starts with that owner.
COPY --from=gameserver-builder --chown=1000:1000 --chmod=755 /empty-directory /traces

# Copy the default config
COPY ["server config/base/", "/"]

# Run as non-root user
USER 1000:1000

ENV LD_LIBRARY_PATH=/opt/insurgency-server:/opt/insurgency-server/bin
ENV SERVER_CONFIG_FILE_PATH=server.cfg
# This is the max that the game allows and determines how many bots can exist at once
ENV MAX_PLAYERS=49
ENV STARTING_MAP=embassy_coop
ENV PORT=27015

# Fast download host: host name plus optional path, WITH NO SCHEME and no trailing slash, e.g.
#   FASTDL_HOST=fastdl.example.com/test
#
# gg2_fastdl reads this off the command line, prepends https:// and sets sv_downloadurl at runtime.
# The client appends the game-relative path itself, and the fastdl image puts its content at the
# image root, so serving that image as the document root is all that is needed:
#   scripts/theaters/x.theater  ->  https://fastdl.example.com/test/scripts/theaters/x.theater
#
# Empty means "no fast download" - clients then pull over the game channel or not at all - so leaving
# this unset degrades to current behaviour rather than breaking startup.
#
# WHY THE SCHEME IS NOT HERE, and must not be added. "+sv_downloadurl <url>" does not survive: the
# engine builds a console command out of each "+cvar value" pair, and "//" in an UNQUOTED console
# token is a comment, so an https:// URL is stored as just "https:". Quoting the value in the
# ENTRYPOINT does not help - the engine strips the quotes off the argv element first. Measured all
# three ways on the test server:
#
#   argv  +sv_downloadurl https://host/path     -> cvar "https:"
#   argv  +sv_downloadurl "https://host/path"   -> cvar "https:"   (quotes stripped, then truncated)
#   ConVar.SetString("https://host/path")       -> cvar "https://host/path"   <- what the plugin does
#
# A scheme-less host has nothing in it for the tokenizer to eat, so it arrives intact and the plugin
# supplies the rest. It is passed as a plain "-" parameter rather than a cvar because a SourceMod
# cvar does not exist yet when the engine processes "+" arguments, and rather than a cfg line because
# THE HOST NAME IS A SECRET - it must stay in the environment and never be committed.
#
# The old failure mode, for whoever hits it next: gg2_fastdl requests "https:/manifest.json", gets
# HTTP 0, never repoints mp_theater_override at the content-hashed theater, and every client then
# fails the theater consistency check. The plugin logs a loud error if it ever sees that state.
ENV FASTDL_HOST=

# Boot fallback for mp_theater_override: the theater the server's OWN image ships, used until
# gg2_fastdl has read the fastdl manifest and repointed the cvar at the content-hashed name the
# fastdl host is actually serving.
#
# THIS HAS TO BE A COMMAND-LINE ARG, not a line in server.cfg or a playlist forced_cvar. Both of
# those are re-applied on every map change, before the theater loads, so either would clobber the
# plugin's value every single map. The command line is applied once at startup.
#
# Empty means "leave the engine default", which is what servers that set the cvar in their own
# server.cfg (main) want - their config runs after this and wins.
ENV THEATER_NAME=

WORKDIR /opt/insurgency-server/run

# GAME_SERVER_LOGIN_TOKEN (https://docs.linuxgsm.com/steamcmd/gslt) args will be added by server administrator
# RCON_PASSWORD args will be added by server administrator
# Arg reference: https://developer.valvesoftware.com/wiki/Command_line_options#Source_Dedicated_Server
ENTRYPOINT [    \
    "server-runner",  \
    "-rcon-port", "${PORT}", \
    "-rcon-password", "${RCON_PASSWORD}", \
    "--", \
    "/opt/insurgency-server/srcds_linux", \
    "-condebug", \
    "-ip", "0.0.0.0", \
    "-game", "insurgency", \
    "-tickrate", "64", \
    "-workshop",    \
    "-norestart",   \
    "-maxplayers", "${MAX_PLAYERS}", \
    "-strictportbind",  \
    "-port", "${PORT}", \
    "-nohltv", \
    "-fastdl_host", "${FASTDL_HOST}", \
    "+sv_setsteamaccount", "${GAME_SERVER_LOGIN_TOKEN}",   \
    "+rcon_password", "${RCON_PASSWORD}",   \
    "+servercfgfile", "${SERVER_CONFIG_FILE_PATH}",    \
    "+map", "${STARTING_MAP}",  \
    "+sv_allowdownload", "1", \
    "+mp_theater_override", "${THEATER_NAME}", \
    "+sv_pure", "0" \
]

# Build the casecache LD_PRELOAD shim. srcds_linux is i386, so the .so MUST be built -m32; the
# readelf checks fail the build if it ever comes out 64-bit. See tools/casecache/ for what it does
# (it eliminates the native-Linux -workshop case-insensitive directory-descent storm that makes
# map changes take minutes and intermittently trips the engine watchdog -> crash).
FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db AS casecache-builder
RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc-multilib libc6-dev-i386 \
    && rm -rf /var/lib/apt/lists/*
COPY tools/casecache/casecache.c /casecache.c
RUN gcc -m32 -shared -fPIC -O2 -Wall -Wno-overflow -o /casecache.so /casecache.c -ldl -lpthread \
    && readelf -h /casecache.so | grep -qE 'Class:[[:space:]]+ELF32' \
    && readelf -h /casecache.so | grep -qE 'Machine:[[:space:]]+Intel 80386'

# ==============================================================================================
# Workshop content
# ==============================================================================================
# Every workshop item a server subscribes to, fetched at build time. This used to be a single
# `srcds -workshop` boot per server, which had two problems.
#
# It was not pinned: the boot took whatever Steam happened to be serving, so two images built a week
# apart could ship different versions of the same item with nothing recording which. And it landed
# all ~20 GB as one layer, so changing any item made every host re-pull all of it, even though
# consecutive versions overlap almost entirely and main and test overlap by 16 GB.
#
# So the set is pinned in workshop.lock.json and the download is split into buckets, each of which
# becomes its own layer. Items are grouped by which servers subscribe to them and then bucketed by a
# hash of their id: the grouping is what lets main and test share blobs, and the hashing is what
# keeps adding an item from reshuffling the rest. See tools/workshop/workshop_lock.py.
#
# The stages below and the COPY lines in each server stage are generated from the lockfile. Do not
# edit them by hand - run `make workshop-lock` to re-pin, `make workshop-render` to regenerate.
#
# One layer per item would be the ideal and is not possible: overlay2 refuses to build past 128
# layers, a server image is already in the fifties, and there are 158 items on main.

FROM ghcr.io/gameservermanagers/steamcmd:ubuntu-24.04@sha256:56b234bcdbe889dd178d5fdd3b33ac1e8b5f14e1fc6d397fa1cbb386012f8033 AS workshop-downloader
# steamcmd rather than srcds because it can fetch one item at a time, which is what makes the
# per-bucket layers possible. Anonymous login is enough for this app's items.
COPY --chmod=0755 tools/workshop/fetch_items.sh /usr/local/bin/fetch-items

# >>> workshop-lock: workshop stages >>>

# 2 items, 72 MB
FROM workshop-downloader AS ws-main-00
RUN fetch-items /out \
    292081732:790027515235326458 \
    1905422214:5920435362875613913

# 4 items, 544 MB
FROM workshop-downloader AS ws-main-01
RUN fetch-items /out \
    1180002850:7214572708555651955 \
    1189448765:4056170938766937542 \
    2110527993:7975018087782544766 \
    2766356125:6479463400607097273

# 4 items, 560 MB
FROM workshop-downloader AS ws-main-02
RUN fetch-items /out \
    346843105:4562216881517298266 \
    1469832785:880450735653051946 \
    2670949874:8682245896844640386 \
    3468251942:147871810786293531

# 6 items, 788 MB
FROM workshop-downloader AS ws-main-03
RUN fetch-items /out \
    2168116352:1165484499061288988 \
    2508715344:8736546735568155784 \
    2538211718:8826513789951879794 \
    2907513227:3136069242206699941 \
    2910284180:4693341428547567106 \
    2962802373:3921036225149865754

# 6 items, 836 MB
FROM workshop-downloader AS ws-main-04
RUN fetch-items /out \
    440046323:5416108014987172053 \
    1482148634:2851875859647825867 \
    2015565348:3186333443082857479 \
    2510398645:3957374782168634407 \
    2835956934:1898071101933825168 \
    2927739938:4619278329072891680

# 2 items, 380 MB
FROM workshop-downloader AS ws-main-05
RUN fetch-items /out \
    2296749488:3207298516843637055 \
    2966432441:9068778289622610671

# 5 items, 670 MB
FROM workshop-downloader AS ws-main-06
RUN fetch-items /out \
    1618602773:8680845855029608507 \
    1734873741:8337097249858118499 \
    1989129424:5101435359388477569 \
    2168078889:3564784398022966987 \
    2832406643:3744120148318909398

# 3 items, 197 MB
FROM workshop-downloader AS ws-main-07
RUN fetch-items /out \
    2635219866:4826755711166472558 \
    2890756233:8357478366560277008 \
    2980224364:8260778967173714576

# 2 items, 238 MB
FROM workshop-downloader AS ws-main-08
RUN fetch-items /out \
    498255733:6367257996313233069 \
    2035514246:5053112404133028501

# 6 items, 605 MB
FROM workshop-downloader AS ws-main-09
RUN fetch-items /out \
    939871975:3187383115376953804 \
    1586281667:4514965458896198226 \
    1617934454:2640211871519254674 \
    1963814261:6188160848502128259 \
    1988310157:435492015601177068 \
    2888146733:1918619030624772103

# 4 items, 852 MB
FROM workshop-downloader AS ws-main-10
RUN fetch-items /out \
    426742049:1989037133240651228 \
    1574936010:5989598263981391839 \
    2208434069:497943373325101089 \
    2688056722:3057792891557444779

# 7 items, 1198 MB
FROM workshop-downloader AS ws-main-11
RUN fetch-items /out \
    939856603:3729484046250516221 \
    1202839339:5903704349326355566 \
    1642088392:8979859932621260656 \
    2071869506:4447287672030291499 \
    2240929834:6018310154481417391 \
    2696258019:1113583986795488174 \
    2802314613:2794686434752646909

# 3 items, 189 MB
FROM workshop-downloader AS ws-main-13
RUN fetch-items /out \
    1083630976:5951646364309842700 \
    2361038040:1973991878036638558 \
    2575300560:2581495078568696044

# 5 items, 744 MB
FROM workshop-downloader AS ws-main-14
RUN fetch-items /out \
    1388556079:7506328278912890784 \
    1787552582:7701490869284518184 \
    1908980534:9073250590849812166 \
    2107007637:2552339605465155175 \
    2522001554:8856847608746742759

# 1 items, 782 MB
FROM workshop-downloader AS ws-main-2521980943
RUN fetch-items /out \
    2521980943:3468337863009197713

# 1 items, 591 MB
FROM workshop-downloader AS ws-main-2717691676
RUN fetch-items /out \
    2717691676:7838671098564091444

# 6 items, 611 MB
FROM workshop-downloader AS ws-main-test-00
RUN fetch-items /out \
    605055192:7505879993060307010 \
    936432939:222893917373466102 \
    1353915069:7226709143889370349 \
    2461902631:7918046699196433317 \
    2744435243:2254290363765609380 \
    2784911431:2164511124571116033

# 5 items, 679 MB
FROM workshop-downloader AS ws-main-test-01
RUN fetch-items /out \
    523594320:2984229718869833638 \
    1388547184:5844965366987463791 \
    2169963412:4483070800200134236 \
    2599050685:8605686671660627961 \
    3071910412:8304690013775379764

# 4 items, 993 MB
FROM workshop-downloader AS ws-main-test-02
RUN fetch-items /out \
    501104499:2343882586547974395 \
    2670960489:199675607531522824 \
    2674972433:707398136148663147 \
    2959755350:2446230438773441704

# 7 items, 669 MB
FROM workshop-downloader AS ws-main-test-03
RUN fetch-items /out \
    890084623:2754384783144156042 \
    2010310686:3187403748196522130 \
    2373005014:480082728338823752 \
    2568914411:3109603200193524535 \
    2651481089:7302109678983218515 \
    2767467973:9073174476896678889 \
    3015821699:145695202577896107

# 3 items, 425 MB
FROM workshop-downloader AS ws-main-test-04
RUN fetch-items /out \
    2300512394:6979611064617911583 \
    2327421432:3857808425297464168 \
    2825248282:6241744185373130480

# 7 items, 1148 MB
FROM workshop-downloader AS ws-main-test-05
RUN fetch-items /out \
    650616844:5482491668660727063 \
    1380424575:3391805046937389357 \
    1584514038:8997348754396304652 \
    1586281347:3277382502552762367 \
    2034193905:477550226658100409 \
    2544674426:413339970850709637 \
    3511353649:6083164722352236093

# 5 items, 958 MB
FROM workshop-downloader AS ws-main-test-06
RUN fetch-items /out \
    878171320:7507269715084438841 \
    2010242125:5781862322255602462 \
    2603024361:7358381616626468171 \
    2787485611:3594300065260875076 \
    3015826914:7613540782522342594

# 6 items, 1461 MB
FROM workshop-downloader AS ws-main-test-07
RUN fetch-items /out \
    1501650494:7136395718723592166 \
    2159576320:3960141545891923957 \
    2767466217:727350829163522396 \
    3008318690:1225988837924648363 \
    3015824154:3603525043181699251 \
    3510794344:7368385883894178914

# 4 items, 343 MB
FROM workshop-downloader AS ws-main-test-08
RUN fetch-items /out \
    795846849:3792504691054639808 \
    1161583627:3860434989988815112 \
    1393527442:4626838514360406962 \
    2908499942:6106615258569841894

# 6 items, 565 MB
FROM workshop-downloader AS ws-main-test-09
RUN fetch-items /out \
    586951234:8473797070162260073 \
    1457936959:1884870229540061173 \
    1893781116:9113502856414502840 \
    2419142919:5433957352462122060 \
    2705735526:5380429294369615820 \
    2834243418:113286430087135582

# 6 items, 777 MB
FROM workshop-downloader AS ws-main-test-10
RUN fetch-items /out \
    573278223:4525263955419968341 \
    822609478:566036081236212778 \
    1202835280:5534120104353542349 \
    1269418802:606946750119732106 \
    1595712656:7745274677332251388 \
    2574250983:7810913647217508199

# 2 items, 118 MB
FROM workshop-downloader AS ws-main-test-11
RUN fetch-items /out \
    2352663377:5520057850735276996 \
    2744181131:4405808069076123380

# 6 items, 664 MB
FROM workshop-downloader AS ws-main-test-12
RUN fetch-items /out \
    283120201:8020516459263424907 \
    1125220551:5506954577651112481 \
    1989125473:5908926899969492934 \
    2678703408:1826381388227950051 \
    3260723441:2219198468267761202 \
    3551935737:7641588715112482498

# 4 items, 451 MB
FROM workshop-downloader AS ws-main-test-13
RUN fetch-items /out \
    1163373032:3349655750213861283 \
    2393118985:764375582873819576 \
    2606328136:7969792235399288716 \
    2749114575:8718220437724226601

# 1 items, 95 MB
FROM workshop-downloader AS ws-main-test-14
RUN fetch-items /out \
    517972533:576011176942774552

# 1 items, 207 MB
FROM workshop-downloader AS ws-main-test-15
RUN fetch-items /out \
    2169943977:5258205641255772385

# 3 items, 205 MB
FROM workshop-downloader AS ws-main-test-16
RUN fetch-items /out \
    890747795:7653388598575063635 \
    2840759249:6355316458712729670 \
    3041234121:1930973293962867595

# 5 items, 528 MB
FROM workshop-downloader AS ws-main-test-17
RUN fetch-items /out \
    939859861:6280776846420524782 \
    2257195565:7624894621768683966 \
    2818856572:6589725085183953568 \
    2967215012:6970049143468764837 \
    3015826569:7747065556920200859

# 5 items, 446 MB
FROM workshop-downloader AS ws-main-test-18
RUN fetch-items /out \
    492051918:5817919254734251493 \
    939870068:725768604512976780 \
    1100976090:8525446416856687709 \
    1172671775:4233021842961099444 \
    1876212727:7904518032334888280

# 1 items, 55 MB
FROM workshop-downloader AS ws-main-test-19
RUN fetch-items /out \
    1989124779:1383075839965324992

# 3 items, 673 MB
FROM workshop-downloader AS ws-main-test-20
RUN fetch-items /out \
    2010901052:3627629245881857934 \
    2191010494:8694843794502362141 \
    2744179612:420708957001672991

# 2 items, 374 MB
FROM workshop-downloader AS ws-main-test-21
RUN fetch-items /out \
    1989120573:823207703301777768 \
    2148192104:6331431788873396653

# 2 items, 263 MB
FROM workshop-downloader AS ws-main-test-22
RUN fetch-items /out \
    2347162033:672385037222312732 \
    2749105820:6636338138602338514

# 3 items, 88 MB
FROM workshop-downloader AS ws-main-test-23
RUN fetch-items /out \
    1379716589:4438945156617216874 \
    2876174607:4348405390400449112 \
    2888145663:1650843569798320655

# 1 items, 778 MB
FROM workshop-downloader AS ws-main-test-2567903738
RUN fetch-items /out \
    2567903738:3511136465013889764

# 1 items, 710 MB
FROM workshop-downloader AS ws-main-test-2588320140
RUN fetch-items /out \
    2588320140:4325154143377075846

# 1 items, 671 MB
FROM workshop-downloader AS ws-main-test-2627393585
RUN fetch-items /out \
    2627393585:3104467432362246609

# 1 items, 653 MB
FROM workshop-downloader AS ws-main-test-2769526047
RUN fetch-items /out \
    2769526047:8527433727767161765

# 1 items, 1700 MB
FROM workshop-downloader AS ws-main-test-859127166
RUN fetch-items /out \
    859127166:4009866035885803093

# 5 items, 350 MB
FROM workshop-downloader AS ws-test-00
RUN fetch-items /out \
    248148672:3283225786388242530 \
    1264090927:3944615759119409023 \
    2608962360:2496454655619823014 \
    2836590374:3341784885173932905 \
    3629465190:5499744124065134872

# 5 items, 806 MB
FROM workshop-downloader AS ws-test-01
RUN fetch-items /out \
    498253639:609297726724840516 \
    852587108:1633066933855324771 \
    863961825:7189683580014268595 \
    2575302067:7629022230891033116 \
    3306889421:7705330428448969031

# 3 items, 191 MB
FROM workshop-downloader AS ws-test-02
RUN fetch-items /out \
    574334931:7686530832889541343 \
    599730897:1253426195698944000 \
    730009401:1138404464281547985

# 9 items, 1017 MB
FROM workshop-downloader AS ws-test-03
RUN fetch-items /out \
    335578709:7015066753210997135 \
    383525894:2434371308443939189 \
    498252536:5342438127531605685 \
    504080476:1494807837084676018 \
    505775175:5037397020300103578 \
    672667761:5193529174717015621 \
    2397669169:8161425723306793127 \
    2397670590:5399862778726293608 \
    2899910052:5024317237275070107

# 6 items, 1328 MB
FROM workshop-downloader AS ws-test-04
RUN fetch-items /out \
    352148389:6377875302578375420 \
    395001767:1605140403241815329 \
    878666586:7235141857794946932 \
    1207457291:1348629247254926438 \
    1743348046:2087851213989604144 \
    2112742937:6648329837005954467

# 4 items, 1019 MB
FROM workshop-downloader AS ws-test-05
RUN fetch-items /out \
    841479518:5541635943979530922 \
    1217898298:2668116666723008061 \
    1562834364:8449820872174600474 \
    2267598925:1274870913738102965
# <<< workshop-lock: workshop stages <<<

# ==============================================================================================
# Server images
# ==============================================================================================
# One stage per server, each built independently from `gameserver`. `main` is the live public
# server; `test` is for trying changes out before they reach `main`. The two are deliberately
# separate all the way down -- separate config directories, separate workshop downloads,
# separate images -- so a change to one cannot affect the other.
#
# The trade-off is that the stages are near-identical by hand. When adding a plugin or changing
# how a server is assembled, apply it to both stages unless the difference is intentional.

# The build's identity for gg2_stats2 (issue #44): the commit and image version the Makefile passes,
# as a SourceMod KeyValues file. Its own stage because the server stages run as uid 1000 and cannot
# write into the root-owned SourceMod tree.
FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db AS build-info
ARG GIT_COMMIT=unknown
ARG IMAGE_VERSION=unknown
RUN mkdir -p /out/addons/sourcemod/configs && \
    printf '"Build"\n{\n\t"commit"\t"%s"\n\t"version"\t"%s"\n}\n' "$GIT_COMMIT" "$IMAGE_VERSION" \
        > /out/addons/sourcemod/configs/gg2_build.cfg && \
    chmod 644 /out/addons/sourcemod/configs/gg2_build.cfg

FROM gameserver AS gameserver-main

# The list the running server reads. Everything on it is fetched at build time by the ws-* stages
# above, not here.
COPY ["server config/main/opt/insurgency-server/insurgency/subscribed_file_ids.txt", "/opt/insurgency-server/insurgency/subscribed_file_ids.txt"]

# The subscribed workshop items, one layer per bucket. --link keeps each layer independent of
# everything above and below it, so a bucket whose contents did not change keeps its digest and
# nobody re-pulls it - and a bucket both servers subscribe to is the same blob in both images.
# --chown because the server rewrites the .acf next to these at runtime.
# >>> workshop-lock: workshop layers: main >>>
COPY --link --chown=1000:1000 --from=ws-main-00 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-01 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-02 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-03 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-04 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-05 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-06 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-07 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-08 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-09 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-10 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-11 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-13 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-14 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-2521980943 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-2717691676 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-00 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-01 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-02 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-03 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-04 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-05 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-06 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-07 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-08 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-09 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-10 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-11 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-12 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-13 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-14 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-15 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-16 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-17 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-18 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-19 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-20 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-21 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-22 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-23 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-2567903738 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-2588320140 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-2627393585 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-2769526047 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-859127166 /out /opt/insurgency-server/steamapps/workshop/content/222880/
# <<< workshop-lock: workshop layers: main <<<

# Copy in the map-specific plugins
COPY --from=sourcemod-plugins-marquis-fix --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-citadel-coop-spawn-fix --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-firesupport --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-databasemigrator --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-loadoutsaver-slots --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-counterattack-countdown --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-restrictedarea --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-bot-flashlights --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-bot-names --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-teamflash --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-punitive-persistence --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-map-logger --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-weapon-spam --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-admin-logger --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-burn --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# Needed by LoadoutSaverSlots.
COPY --from=sourcemod-plugins-gg2-theater-items --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-cache-protect --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-connection-tracker --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-damage --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-discord --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-forceauthorize --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-forceretry --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-fuckyeah --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-hostname-rounds --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-insurgency --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-kill-entities --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# I don't want plugins writing to the config directory if I can avoid it, because this allows them to execute arbitrary commands.
# COPY --from=sourcemod-plugins-gg2-map-changeups --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-medic-tracker --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-messages --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-mstats2 --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# Stats v2 (issue #44).
COPY --from=sourcemod-plugins-gg2-stats2 --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# This seems unnecessary for now
# COPY --from=sourcemod-plugins-gg2-playlist-hax --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-hint --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-show-health-simp --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-spectalk --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-spectator --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# Its rules come from main's own configs/gg2_strip_entities.cfg, which replaces the plugin's default.
COPY --from=sourcemod-plugins-gg2-strip-entities --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-supply --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-teamkill --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-votekick-immunity --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-bm2-respawn --chown=0:0 /insurgency /opt/insurgency-server/insurgency/

# Copy in the remaining main config files
COPY ["server config/main/", "/"]

# Generated from workshop.lock.json by `make server-image-*` (not committed), and the reason the
# server treats the items above as already installed and current instead of re-downloading all of
# them on first boot. Copied again here only to own it: the engine rewrites it on every boot, and
# the bulk copy above lands it as root.
COPY --chown=1000:1000 ["server config/main/opt/insurgency-server/steamapps/workshop/appworkshop_222880.acf", "/opt/insurgency-server/steamapps/workshop/appworkshop_222880.acf"]

# Install the casecache LD_PRELOAD shim and enable it for the server.
# Set LAST so the shim is only ever active at runtime. The index it builds is frozen at process
# start, so anything that writes to the game tree wants to have finished before it exists.
# LD_PRELOAD via ENV also reaches the 64-bit server-runner wrapper, which logs a harmless
# "wrong ELF class" and ignores it; only the 32-bit srcds_linux loads the shim. To disable the
# shim at runtime without a rebuild, set CASECACHE_DISABLE=1 (it becomes a pure passthrough).
COPY --from=casecache-builder /casecache.so /opt/insurgency-server/casecache.so
ENV LD_PRELOAD=/opt/insurgency-server/casecache.so
# Subtrees the server WRITES and then READS BACK at runtime, which the shim must not answer from its
# startup index. Colon-separated substrings of the absolute path.
#
# scripts/theaters is here because gg2_fastdl downloads the content-hashed theater to
# "<name>.theater.part" and renames it into place. The shim's dirty set only records the path a
# write syscall named, and rename(2) is not interposed, so the final name was in neither the index
# nor the dirty set: the server downloaded all six theater files correctly and then could not open
# its own download ("... is missing after download - not switching the theater"), which left
# mp_theater_override on the unhashed name and every client failing the consistency check.
#
# Note this does NOT match a workshop item's own scripts/theaters - those live under /steamapps/ -
# so the hot path for the case-insensitive descent stays indexed.
#
# /insurgency/models is here for the same reason, and it is NOT optional. The server needs the
# fastdl models on disk itself, not just the client: viewmodel animation is selected server-side
# (SelectWeightedSequence against the server's copy, sequence index networked to the client), so a
# server missing the .mdl leaves the client rendering the model perfectly and never animating it,
# with no error on either side. gg2_fastdl now downloads them, which means it creates the directory
# after the index is frozen - and an unexcluded path under an indexed ancestor gets an authoritative
# ENOENT from resolve(), so the files would be written and then be invisible.
ENV CASECACHE_EXCLUDE=/insurgency/scripts/theaters:/insurgency/models

# Which build this is, for gg2_stats2's server_builds/server_boots (issue #44). Last, so a new commit
# only changes this one small layer.
COPY --from=build-info --chown=0:0 /out/ /opt/insurgency-server/insurgency/


FROM gameserver AS gameserver-test

# The theater this image ships, used until gg2_fastdl has read the fastdl manifest and repointed the
# cvar at the hashed name being served. Unlike main, test does not set mp_theater_override in its
# server.cfg or playlist - deliberately, because both are re-applied every map change and would
# clobber the plugin. See ENV THEATER_NAME in the gameserver stage.
ENV THEATER_NAME=theater_tug_nvg_default

# The list the running server reads. Everything on it is fetched at build time by the ws-* stages
# above, not here.
COPY ["server config/test/opt/insurgency-server/insurgency/subscribed_file_ids.txt", "/opt/insurgency-server/insurgency/subscribed_file_ids.txt"]

# The subscribed workshop items, one layer per bucket. --link keeps each layer independent of
# everything above and below it, so a bucket whose contents did not change keeps its digest and
# nobody re-pulls it - and a bucket both servers subscribe to is the same blob in both images.
# --chown because the server rewrites the .acf next to these at runtime.
# >>> workshop-lock: workshop layers: test >>>
COPY --link --chown=1000:1000 --from=ws-main-test-00 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-01 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-02 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-03 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-04 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-05 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-06 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-07 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-08 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-09 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-10 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-11 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-12 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-13 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-14 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-15 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-16 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-17 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-18 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-19 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-20 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-21 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-22 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-23 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-2567903738 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-2588320140 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-2627393585 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-2769526047 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-main-test-859127166 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-test-00 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-test-01 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-test-02 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-test-03 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-test-04 /out /opt/insurgency-server/steamapps/workshop/content/222880/
COPY --link --chown=1000:1000 --from=ws-test-05 /out /opt/insurgency-server/steamapps/workshop/content/222880/
# <<< workshop-lock: workshop layers: test <<<

# Copy in the map-specific plugins
COPY --from=sourcemod-plugins-marquis-fix --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-citadel-coop-spawn-fix --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-firesupport --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-databasemigrator --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-loadoutsaver-slots --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-counterattack-countdown --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-restrictedarea --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-bot-flashlights --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-bot-names --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-teamflash --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-punitive-persistence --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-map-logger --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-weapon-spam --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-admin-logger --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-burn --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# Test server only: the M107 these rounds belong to is granted by the test theater alone.
COPY --from=sourcemod-plugins-gg2-theater-items --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-heavy-ammo --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-bomber --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# Test server only: needs gg2_theater_items, and is not wanted on main.
COPY --from=sourcemod-plugins-gg2-easter-eggs --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-cache-protect --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-connection-tracker --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-damage --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-discord --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-forceauthorize --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-forceretry --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-fuckyeah --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-hostname-rounds --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-insurgency --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-kill-entities --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# Experimental: bots blind-firing into smoke. Test server only, and inert until
# sm_bot_smoke_suppress_enabled is set to 1.
COPY --from=sourcemod-plugins-gg2-bot-smoke-suppress --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# I don't want plugins writing to the config directory if I can avoid it, because this allows them to execute arbitrary commands.
# COPY --from=sourcemod-plugins-gg2-map-changeups --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-medic-tracker --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-messages --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-mstats2 --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# Stats v2 (issue #44).
COPY --from=sourcemod-plugins-gg2-stats2 --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
# This seems unnecessary for now
# COPY --from=sourcemod-plugins-gg2-playlist-hax --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-hint --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-show-health-simp --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-spectalk --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-spectator --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-strip-entities --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-supply --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-teamkill --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-gg2-votekick-immunity --chown=0:0 /insurgency /opt/insurgency-server/insurgency/
COPY --from=sourcemod-plugins-bm2-respawn --chown=0:0 /insurgency /opt/insurgency-server/insurgency/

# Copy in the remaining test config files
COPY ["server config/test/", "/"]

# Generated from workshop.lock.json by `make server-image-*` (not committed), and the reason the
# server treats the items above as already installed and current instead of re-downloading all of
# them on first boot. Copied again here only to own it: the engine rewrites it on every boot, and
# the bulk copy above lands it as root.
COPY --chown=1000:1000 ["server config/test/opt/insurgency-server/steamapps/workshop/appworkshop_222880.acf", "/opt/insurgency-server/steamapps/workshop/appworkshop_222880.acf"]

# Install the casecache LD_PRELOAD shim and enable it for the server.
# Set LAST so the shim is only ever active at runtime. The index it builds is frozen at process
# start, so anything that writes to the game tree wants to have finished before it exists.
# LD_PRELOAD via ENV also reaches the 64-bit server-runner wrapper, which logs a harmless
# "wrong ELF class" and ignores it; only the 32-bit srcds_linux loads the shim. To disable the
# shim at runtime without a rebuild, set CASECACHE_DISABLE=1 (it becomes a pure passthrough).
COPY --from=casecache-builder /casecache.so /opt/insurgency-server/casecache.so
ENV LD_PRELOAD=/opt/insurgency-server/casecache.so
# Subtrees the server WRITES and then READS BACK at runtime, which the shim must not answer from its
# startup index. Colon-separated substrings of the absolute path.
#
# scripts/theaters is here because gg2_fastdl downloads the content-hashed theater to
# "<name>.theater.part" and renames it into place. The shim's dirty set only records the path a
# write syscall named, and rename(2) is not interposed, so the final name was in neither the index
# nor the dirty set: the server downloaded all six theater files correctly and then could not open
# its own download ("... is missing after download - not switching the theater"), which left
# mp_theater_override on the unhashed name and every client failing the consistency check.
#
# Note this does NOT match a workshop item's own scripts/theaters - those live under /steamapps/ -
# so the hot path for the case-insensitive descent stays indexed.
#
# /insurgency/models is here for the same reason, and it is NOT optional. The server needs the
# fastdl models on disk itself, not just the client: viewmodel animation is selected server-side
# (SelectWeightedSequence against the server's copy, sequence index networked to the client), so a
# server missing the .mdl leaves the client rendering the model perfectly and never animating it,
# with no error on either side. gg2_fastdl now downloads them, which means it creates the directory
# after the index is frozen - and an unexcluded path under an indexed ancestor gets an authoritative
# ENOENT from resolve(), so the files would be written and then be invisible.
ENV CASECACHE_EXCLUDE=/insurgency/scripts/theaters:/insurgency/models


# Fast download content. Only the plugin ships here - the list of files it advertises, and the name
# of the theater it has to match, both come from manifest.json on the fastdl host at map start. That
# is what lets the content image be republished without rebuilding or redeploying this one.
COPY --from=sourcemod-plugins-gg2-fastdl --chown=0:0 /insurgency /opt/insurgency-server/insurgency/

# Which build this is, for gg2_stats2's server_builds/server_boots (issue #44). Last, so a new commit
# only changes this one small layer.
COPY --from=build-info --chown=0:0 /out/ /opt/insurgency-server/insurgency/
