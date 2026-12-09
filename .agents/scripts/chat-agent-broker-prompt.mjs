// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-prompt.mjs — the per-turn system prompt section that tells a session
// how to call chat-agent-broker.mjs with that turn's capability.

function filesLines(broker) {
  const link = broker.dav ? ", `/v1/files/link?path=` (repeatable: clickable /f/ links; give one for every file you mention)" : "";
  return [
    `- \`/v1/files/list?path=\`, \`/v1/files/find?q=&path=\`, \`/v1/files/read?path=&offset=&limit=\` (text; PDF, Word and Excel are extracted), \`/v1/files/raw?path=\` (bytes; save under your scratch folder, delete afterwards)${link}.`,
    "- File access is limited to what every person in this channel can see in Nextcloud. A 403 means someone here cannot see it: say so and suggest a direct message or a channel with the right people; never work around it.",
  ];
}

function issueLines(broker, h) {
  const desk = broker.issues;
  const searchScope = desk.cfg.searchAll ? "titles of all issues" : `only issues labelled ${desk.marker}`;
  const viewScope = desk.marker ? ` (issues labelled ${desk.marker})` : "";
  const types = Object.keys(desk.cfg.typeLabels).join("\"|\"");
  return [
    `- Issues on ${desk.repo}: \`/v1/issues/search?q=\` (check for duplicates first; ${searchScope}), \`/v1/issues/view?number=\`${viewScope}, and \`curl -s ${h} -H 'Content-Type: application/json' -X POST ${broker.url}/v1/issues --data @issue.json\` with {"type": "${types}", "title", "body"}.`,
    "- The broker adds the review hold, the requester labels and a footer naming who asked, here; you cannot change them. File only after the requester has confirmed your summary, and reply with the issue link.",
  ];
}

function dataLines(broker, h) {
  return [
    `- Live data: \`curl -s ${h} ${broker.url}/v1/data\` lists the named queries (description, parameters, visibility); run one with \`/v1/data/run?name=<query>&<param>=<value>\` (percent-encode values). These are the only data queries available: you cannot write SQL or reach the database another way, and they never change data.`,
    "- Answer from the returned rows, say the figures were read at `readAt`, and link the public pages they include. A 403 means the query is team-only and someone in this channel is not a known account. A question no query covers is a feature request: offer to file it.",
  ];
}

/** System prompt section for one turn: the capability and how to use it. */
export function brokerPromptSection(broker, cap) {
  const h = `-H "Authorization: Bearer ${cap}"`;
  const url = broker.url;
  const lines = [
    "## Broker (files, issues and data)",
    `This turn's capability (valid until you reply; never post it in the channel): \`${cap}\``,
    `Base URL ${url}. Every request needs ${h}. Paths are relative to the shared Nextcloud files root; percent-encode them in the quoted URL (\`'${url}/v1/files/list?path=Brand%20Assets'\`, \`/\` as %2F). Do not use \`curl -G --data-urlencode\`: the command policy blocks it.`,
    `- \`curl -s ${h} ${url}/v1/scope\`: who is in this channel, the requesters, and the folders you may use here.`,
  ];
  if (broker.files) lines.push(...filesLines(broker));
  if (broker.issues) lines.push(...issueLines(broker, h));
  if (broker.data) lines.push(...dataLines(broker, h));
  return lines.join("\n");
}
