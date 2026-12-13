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

function holdLine(desk, turn) {
  if (!desk.maintainerTurn(turn)) {
    return "- The broker adds the review hold (`hold-for-review`), the requester labels and a footer naming who asked, here; you cannot change them. File only after the requester has confirmed your summary, and reply with the issue link.";
  }
  const extra = desk.cfg.maintainerLabels.length ? ` and adds ${desk.cfg.maintainerLabels.map((l) => `\`${l}\``).join(", ")}` : "";
  return `- This turn's requesters are all maintainers, so the broker files without the review hold${extra}, plus the requester labels and a footer. Send \`"hold": true\` if they want it held for review. File only after the requester has confirmed your summary, and reply with the issue link.`;
}

function issueLines(broker, h, turn) {
  const desk = broker.issues;
  const searchScope = desk.cfg.searchAll ? "titles of all issues" : `only issues labelled ${desk.marker}`;
  const viewScope = desk.marker ? ` (issues labelled ${desk.marker})` : "";
  const types = Object.keys(desk.cfg.typeLabels).join("\"|\"");
  return [
    `- Issues on ${desk.repo}: \`/v1/issues/search?q=\` (check for duplicates first; ${searchScope}), \`/v1/issues/view?number=\`${viewScope}, and \`curl -s ${h} -H 'Content-Type: application/json' -X POST ${broker.url}/v1/issues --data @issue.json\` with {"type": "${types}", "title", "body"}.`,
    holdLine(desk, turn),
  ];
}

function dataLines(broker, h) {
  return [
    `- Live data: \`curl -s ${h} ${broker.url}/v1/data\` lists the named queries (description, parameters, visibility, any group restriction); \`GET /v1/scope\` shows which ones this channel may run (\`data.queriesHere\`); run one with \`/v1/data/run?name=<query>&<param>=<value>\` (percent-encode values). These are the only data queries available: you cannot write SQL or reach the database another way, and they never change data.`,
    "- Answer from the returned rows, say the figures were read at `readAt`, and link the public pages they include. A 403 means someone in this channel may not see that query's figures (an unknown account, or a reader outside its groups): repeat the broker's reason, suggest a direct message or a channel of the right people, and never work around it. A question no query covers is a feature request: offer to file it.",
  ];
}

/** System prompt section for one turn: the capability and how to use it. */
export function brokerPromptSection(broker, cap, turn) {
  const h = `-H "Authorization: Bearer ${cap}"`;
  const url = broker.url;
  const lines = [
    "## Broker (files, issues and data)",
    `This turn's capability (valid until you reply; never post it in the channel): \`${cap}\``,
    `Base URL ${url}. Every request needs ${h}. Paths are relative to the shared Nextcloud files root; percent-encode them in the quoted URL (\`'${url}/v1/files/list?path=Brand%20Assets'\`, \`/\` as %2F). Do not use \`curl -G --data-urlencode\`: the command policy blocks it.`,
    `- \`curl -s ${h} ${url}/v1/scope\`: who is in this channel, the requesters, and the folders you may use here.`,
  ];
  if (broker.files) lines.push(...filesLines(broker));
  if (broker.issues) lines.push(...issueLines(broker, h, turn));
  if (broker.data) lines.push(...dataLines(broker, h));
  return lines.join("\n");
}
