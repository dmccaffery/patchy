# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# The patchy-workspace skill as a kagent OCI skill source: only the package,
# FROM scratch. AgentTemplate skills[].source.path selects patchy-workspace.
#
# Modes must leave directories owner-writable. kagent mounts the image
# read-only, but its harness materializes the skill into /data, recreating
# each entry with the image's mode. --chmod also applies to the parent
# directories a COPY creates, so a read-only mode here (0555) made
# patchy-workspace/ unwritable and every golden actor crashed with
# "open .../patchy-workspace/SKILL.md: permission denied".
FROM scratch
COPY --chmod=0755 patchy-workspace/scripts/ /patchy-workspace/scripts/
COPY --chmod=0644 patchy-workspace/SKILL.md /patchy-workspace/SKILL.md
