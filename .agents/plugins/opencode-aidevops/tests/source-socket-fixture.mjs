// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { homedir } from "node:os";
import { join } from "node:path";

// The validator's private HOME is already scratch. Nesting another workspace
// below it exceeds the kernel's Unix socket path limit on macOS.
export function socketParent() {
  return process.env.AIDEVOPS_VALIDATION_ROOT ? homedir() : join(homedir(), ".aidevops", ".agent-workspace", "tmp");
}
