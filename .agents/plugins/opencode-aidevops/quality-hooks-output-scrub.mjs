// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/** Credential transcript scrubbing shared by OpenCode post-tool hooks. */

import { parseStructuredText } from "./structured-text-parser.mjs";
import { scrubEscapedNonStringCredentials } from "./escaped-credential-values.mjs";
import { followingLineText, isCodeOrProseValue } from "./display-redaction.mjs";
import { stripVTControlCharacters } from "node:util";

export {
  appendDisplayRedactionNote,
  DISPLAY_REDACTION_NOTE_PREFIX,
  displayRedactionNote,
  isCodeOrProseValue,
} from "./display-redaction.mjs";

const CREDENTIAL_PATTERN =
  /(^|[^A-Za-z0-9_-])(sk-|GOCSPX-|ghp_|gho_|ghs_|ghu_|github_pat_|glpat-|xoxb-|xoxp-|AIza)[A-Za-z0-9_-]{10,}/g;
const NAMED_CREDENTIAL_ASSIGNMENT_PATTERN =
  /(^|[^A-Za-z0-9_])((?:"[A-Za-z_][A-Za-z0-9_. -]*"|'[A-Za-z_][A-Za-z0-9_. -]*'|(?:API[ \t]+KEY|PRIVATE[ \t]+KEY|SECRET[ \t]+KEY|ACCESS[ \t]+TOKEN|AUTH[ \t]+TOKEN|CLIENT[ \t]+SECRET|USER[ \t]+PASSWORD)|[A-Za-z_][A-Za-z0-9_.-]*))(\s*(?::=|=>|=(?!=)|:(?![:=]))\s*)(\$\{[A-Za-z_][A-Za-z0-9_]*(?::?[-?=+])?\}|"(?:\\.|[^"\\])*"[^\r\n\s,}\])&;|<>]*|'(?:\\.|[^'\\])*'[^\r\n\s,}\])&;|<>]*|\[[^\r\n\s,};&|<>]*\][^\r\n\s,}\])&;|<>]*|<[^>\r\n]*>[^\r\n\s,}\])&;|<>]*|\([^()\r\n]*\)[^\r\n\s,}\])&;|<>]*|not[ \t]+set(?=$|[\s,}\])&;|<>])|[^\s,}\])&;|<>]+)/gim;
// scheme://user:password@host (any scheme); captures through the ":" before the password.
const URL_USERINFO_PATTERN = /\b([A-Za-z][A-Za-z0-9+.-]*:\/\/[^\s:@/"'<>\\]+:)([^\s@/"'<>\\]+)(?=@)/g;
// {"name":"X_PASSWORD","value":"secret"} where the secret name is a sibling field.
const NAME_VALUE_PAIR_PATTERN =
  /(\\?"(?:name|key|variable)\\?"\s*:\s*\\?"([^"\\]*)\\?"\s*,\s*\\?"value\\?"\s*:\s*\\?")([^"\\]+)(?=\\?")/gi;
// JSON records embedded in plain text with escaped quotes (not standalone JSON).
const ESCAPED_CREDENTIAL_ASSIGNMENT_PATTERN =
  /(\\"([A-Za-z_][A-Za-z0-9_. -]*)\\"\s*[:=]\s*\\")((?:[^"\\]|\\\\(?:\\.|[^\\])|\\[^"\\])*)(?=\\")/gi;
const PEM_BEGIN_MARKER = "-----BEGIN ";
const PEM_KEY_SUFFIX = "PRIVATE KEY-----";
const PEM_LABEL_PATTERN = /^[A-Z0-9 ]*$/;
const PLACEHOLDER_VALUES = new Set([
  "",
  "***",
  "[redacted]",
  "[redacted-credential]",
  "[redacted-private-key]",
  "(not set)",
  "<redacted>",
  "missing",
  "none",
  "not set",
  "null",
  "undefined",
]);

export const REDACTION_TOKEN = "[redacted-credential]";
export const PEM_REDACTION_TOKEN = "[redacted-private-key]";
const IDENTIFIER_FIELD_NAMES = new Set(["KEY", "NAME", "VARIABLE"]);
const VALUE_FIELD_NAMES = new Set(["VALUE"]);

function scrubPrivateKeys(text) {
  const chunks = [];
  let cursor = 0;
  let count = 0;
  while (cursor < text.length) {
    const start = text.indexOf(PEM_BEGIN_MARKER, cursor);
    if (start < 0) break;
    const labelStart = start + PEM_BEGIN_MARKER.length;
    const suffixStart = text.indexOf(PEM_KEY_SUFFIX, labelStart);
    if (suffixStart < 0) break;
    const label = text.slice(labelStart, suffixStart);
    const headerEnd = suffixStart + PEM_KEY_SUFFIX.length;
    if (!PEM_LABEL_PATTERN.test(label)) {
      chunks.push(text.slice(cursor, labelStart));
      cursor = labelStart;
      continue;
    }
    const endMarker = `-----END ${label}${PEM_KEY_SUFFIX}`;
    const nextStart = text.indexOf(PEM_BEGIN_MARKER, headerEnd);
    const segmentEnd = nextStart < 0 ? text.length : nextStart;
    const relativeEnd = text.slice(headerEnd, segmentEnd).indexOf(endMarker);
    if (relativeEnd < 0) {
      chunks.push(text.slice(cursor, headerEnd));
      cursor = headerEnd;
      continue;
    }
    const end = headerEnd + relativeEnd;
    chunks.push(text.slice(cursor, start), PEM_REDACTION_TOKEN);
    cursor = end + endMarker.length;
    count++;
  }
  chunks.push(text.slice(cursor));
  return { scrubbed: chunks.join(""), count };
}

function unquote(value) {
  const trimmed = String(value).trim();
  const quote = trimmed.at(0);
  if ((quote === '"' || quote === "'") && trimmed.endsWith(quote)) return trimmed.slice(1, -1);
  return trimmed;
}

function normalizeFieldName(name) {
  return unquote(name)
    .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
    .replace(/[-.\s]+/g, "_")
    .toUpperCase();
}

function isSensitiveFieldName(name) {
  return /(?:^|_)(?:API_?KEY|PRIVATE_KEY|SECRET_KEY|ACCESS_KEY|ACCESS_KEY_ID|ENCRYPTION_KEY|SIGNING_KEY|KEY_STRING|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIALS?)$/.test(
    normalizeFieldName(name),
  );
}

// Shell references with no literal default (`$VAR`, `${VAR}`, `${VAR:-}`) carry no secret.
const SHELL_REFERENCE_PATTERN = /^\$(?:[A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*(?::?[-?=+])?\})$/;

function isPlaceholderValue(value) {
  const bare = unquote(value);
  return PLACEHOLDER_VALUES.has(bare.toLowerCase()) || SHELL_REFERENCE_PATTERN.test(bare);
}

function preservesSensitiveValue(value) {
  return value == null || (typeof value === "string" && isPlaceholderValue(value));
}

function isIdentifierFieldName(name) {
  return IDENTIFIER_FIELD_NAMES.has(normalizeFieldName(name));
}

function isValueFieldName(name) {
  return VALUE_FIELD_NAMES.has(normalizeFieldName(name));
}

function redactAssignedValue(value) {
  if (isPlaceholderValue(value)) return value;
  const quote = value.at(0);
  if ((quote === '"' || quote === "'") && value.endsWith(quote)) {
    return `${quote}${REDACTION_TOKEN}${quote}`;
  }
  if (quote === "(" && value.endsWith(")")) return `(${REDACTION_TOKEN})`;
  return REDACTION_TOKEN;
}

/** Redact the last capture group per match; `named` also gates on a sensitive field name (group 2). */
function redactGroupValues(pattern, text, named) {
  let count = 0;
  const replaced = text.replace(pattern, (match, ...groups) => {
    const skip = isPlaceholderValue(groups[named ? 2 : 1]) || (named && !isSensitiveFieldName(groups[1]));
    count += skip ? 0 : 1;
    return skip ? match : `${groups[0]}${REDACTION_TOKEN}`;
  });
  return { text: replaced, count };
}

/** Scrub known token prefixes and unknown-format values under sensitive names. */
function scrubPlainCredentials(text) {
  const { scrubbed: pemScrubbed, count: pemCount } = scrubPrivateKeys(text);
  let count = pemCount;
  const nonStringScrubbed = scrubEscapedNonStringCredentials(pemScrubbed, isSensitiveFieldName, REDACTION_TOKEN);
  count += nonStringScrubbed.count;
  const escapedScrubbed = redactGroupValues(ESCAPED_CREDENTIAL_ASSIGNMENT_PATTERN, nonStringScrubbed.text, true);
  const pairScrubbed = redactGroupValues(NAME_VALUE_PAIR_PATTERN, escapedScrubbed.text, true);
  const urlScrubbed = redactGroupValues(URL_USERINFO_PATTERN, pairScrubbed.text, false);
  count += escapedScrubbed.count + pairScrubbed.count + urlScrubbed.count;
  // Match the entire bearer (including JWT dots, slashes and padding) before
  // an assignment or prefix matcher can replace only the first segment.
  const bearerScrubbed = urlScrubbed.text.replace(/\b(Bearer[ \t]+)[\w.~+/-]+=*/gi, (_match, scheme) => {
    count++;
    return `${scheme}${REDACTION_TOKEN}`;
  });
  const namedScrubbed = bearerScrubbed.replace(
    NAMED_CREDENTIAL_ASSIGNMENT_PATTERN,
    (match, boundary, name, separator, value, offset, source) => {
      const keep = !isSensitiveFieldName(name)
        || isCodeOrProseValue(separator, value, followingLineText(source, offset + match.length));
      const redacted = keep ? value : redactAssignedValue(value);
      if (redacted === value) return match;
      count++;
      return `${boundary}${name}${separator}${redacted}`;
    },
  );
  const scrubbed = namedScrubbed.replace(CREDENTIAL_PATTERN, (_match, boundary) => {
    count++;
    return `${boundary}${REDACTION_TOKEN}`;
  });
  return { scrubbed, count };
}

export function scrubCredentials(text) {
  const plain = text.includes("\x1b") ? stripVTControlCharacters(text) : text;
  const parsed = parseStructuredText(plain);
  const scrubbed = parsed && scrubValue(parsed.value);
  const result = scrubbed?.count > 0
    ? { scrubbed: parsed.stringify(scrubbed.value), count: scrubbed.count }
    : scrubPlainCredentials(plain);
  return result.count ? result : { scrubbed: text, count: 0 };
}

function scrubValue(value) {
  if (typeof value === "string") return scrubTextValue(value);
  if (Array.isArray(value)) return scrubSequence(value);
  if (value !== null && typeof value === "object") return scrubMapping(value);
  return { value, count: 0 };
}

function scrubTextValue(value) {
  const parsed = parseStructuredText(value);
  const scrubbed = parsed && scrubValue(parsed.value);
  return scrubbed?.count > 0
    ? { value: parsed.stringify(scrubbed.value), count: scrubbed.count }
    : renameScrubbedText(value);
}

function renameScrubbedText(value) {
  const { scrubbed, count } = scrubCredentials(value);
  return { value: scrubbed, count };
}

function scrubSequence(value) {
  return value.reduce(
    (result, item) => {
      const scrubbed = scrubValue(item);
      result.value.push(scrubbed.value);
      result.count += scrubbed.count;
      return result;
    },
    { value: [], count: 0 },
  );
}

function scrubMapping(value) {
  const hasSensitiveIdentifier = Object.entries(value).some(
    ([key, nestedValue]) =>
      isIdentifierFieldName(key) && typeof nestedValue === "string" && isSensitiveFieldName(nestedValue),
  );
  return Object.entries(value).reduce((result, [key, nestedValue]) => {
    const scrubbed = shouldRedactField(key, nestedValue, hasSensitiveIdentifier)
      ? { value: REDACTION_TOKEN, count: 1 }
      : scrubValue(nestedValue);
    result.value[key] = scrubbed.value;
    result.count += scrubbed.count;
    return result;
  }, { value: {}, count: 0 });
}

function shouldRedactField(key, value, hasSensitiveIdentifier) {
  return !preservesSensitiveValue(value) && (
    isSensitiveFieldName(key) || (hasSensitiveIdentifier && isValueFieldName(key))
  );
}

/** Scrub credentials from any JSON-serialisable tool output. */
export function scrubToolOutput(output) {
  const { value, count } = scrubValue(output);
  return { output: value, redacted: count > 0, count };
}
