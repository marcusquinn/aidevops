// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { defaultSecretValueRedactor } from "./registered-value-redaction.mjs";
import { scrubCredentials } from "./quality-hooks-output-scrub.mjs";

// Background completions are synthetic chat parts, not tool.execute.after
// events. Only touch those parts; ordinary human input must remain verbatim.
export function scrubBackgroundResults(output, redactor = defaultSecretValueRedactor()) {
  for (const message of output?.messages ?? []) {
    for (const part of message.parts ?? []) {
      if (part.type !== "text" || !part.text?.includes("<background-result")) continue;
      if (!part.synthetic && message.info?.role !== "system") continue;
      try {
        part.text = scrubCredentials(redactor.redactText(part.text).text).scrubbed;
      } catch {
        part.text = "[background output withheld: credential filter failed]";
      }
    }
  }
}
