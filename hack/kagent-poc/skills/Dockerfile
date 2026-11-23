# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# The patchy-workspace skill as a kagent OCI skill source: only the package,
# FROM scratch. AgentTemplate skills[].source.path selects patchy-workspace.
FROM scratch
COPY --chmod=0555 patchy-workspace/scripts/ /patchy-workspace/scripts/
COPY --chmod=0444 patchy-workspace/SKILL.md /patchy-workspace/SKILL.md
