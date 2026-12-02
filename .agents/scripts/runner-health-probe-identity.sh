#!/bin/sh
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#41061: match the plugin's PATH-resolved own-process start identity read.
# Keep expansion in this fixture, never in the sandbox helper's argv.
exec ps -p "$$" -o lstart=
