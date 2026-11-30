---
name: humanise
version: 1.2.0
description: Default edit of product copy and professional documents for natural voice, specificity, calibrated claims, and removal of generic AI writing patterns.
upstream: https://github.com/blader/humanizer
upstream_version: 2.1.1
mode: subagent
tools:
  read: true
  write: true
  edit: true
  bash: false
  glob: true
  grep: true
  webfetch: false
  task: false
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Humanise Product Copy and Professional Documents

Default final editorial pass for product-facing copy and for professional documents written for external readers, based on Wikipedia's "Signs of AI writing" (WikiProject AI Cleanup). Apply it after channel adaptation and batch related outputs when practical. An explicit `/humanise` request may apply it to any supplied prose.

## Scope and precedence

- Explicit user direction and current project brand evidence override aidevops defaults. Without either, use direct, specific, opinionated prose grounded in product evidence.
- The patterns below diagnose mechanical habits; they are not banned tokens. Preserve precise standard terminology, verified claims, intentional typography, and the medium-aware layout in `content/production-writing.md`.
- Never invent opinions, first-person experience, humour, quirks, mistakes, uncertainty, or facts to appear human.

## Voice

Avoiding AI patterns is half the job. Sterile, voiceless writing is as obvious as slop.

**Soulless signs:** uniform sentence length, no perspective, no uncertainty, no first-person when the author has supplied one, no humour when the brand uses it, or a press-release cadence. **Fix:** Use approved opinions and trade-offs. Vary rhythm. Acknowledge real complexity. Use the author's truthful person: "I" for an individual, "we" for a firm or team writing for a client. Be specific. Allow natural asymmetry without manufacturing errors.

### Evidence for a known voice

- Prefer explicit corrections and approved before/after edits.
- Use current published copy as supporting evidence; treat older copy cautiously.
- Do not infer public voice from hurried prompts, punctuation, or chat formatting.
- If a competitor could publish a sentence unchanged, add a product-specific fact, mechanism, trade-off, consequence, or approved opinion; otherwise cut it.
- Humanise the prose, not technical facts, identifiers, links, verification steps, or intentional layout.

## Professional documents

Statements, submissions, proposals, client reports and formal letters are read by people who check claims and act on them: officers, committees, clients, tribunals. Confidence comes from evidence placed where the reader needs it. Apply the patterns with these adjustments:

- **Observation vs inference.** State what was seen, measured or read without a hedge. Hedge only the inference, once, at the claim, with its basis ("likely, given the 1912 map"). If a cheap source would settle it, check the source instead of hedging. Word the same inference the same way everywhere; never hedge it in one section and assert it in another.
- **Thin evidence.** Historical or anecdotal claims with few primary sources are acceptable. Say what was searched and what it showed, give the most likely reading and why, then stop. Do not add a sentence saying what the claim is not.
- **Answer the reader's questions with facts.** Anticipating what each reader will ask or worry about is good practice: put the fact, measurement or source that answers it where the question arises. A contrast earns its place when it names an alternative the reader is actually weighing ("weighted sashes, not spiral balances"); cut contrasts that deny a reading nobody proposed (#9, #25).
- **Own the judgment.** Professional opinion is evidence too. State it as the author's, once, with its reason ("We consider the bay the most important opening: it is the largest and nearest the street"); do not dress it as fact or hedge it away.
- **Name the actor.** Use "we" (or the named party) for searches, surveys, decisions and judgments: "We found no record of the builder", "We considered secondary glazing and chose slimline units because…". State facts about the subject plainly, without "we".
- **Keep deliberate repetition.** Verbatim policy tests, defined terms, unit references and labelled sections are how the reader navigates and quotes the document; #11, #14 and #15 do not apply to them.
- **Conclusions restate findings.** Leave the author's diligence for the reader to judge (#26).

## Patterns

Format: **#. Name** — *trigger words* — problem — fix.

**1. Undue Significance** — *stands/serves as, testament, vital/crucial/pivotal, underscores importance, reflects broader, evolving landscape, key turning point* — claims things represent broader trends. State what the thing actually does.

**2. Undue Notability** — *independent coverage, local/national media outlets, written by a leading expert* — notability without context. Name the source and what was said.

**3. Superficial -ing Analyses** — *highlighting/underscoring/emphasising..., ensuring..., reflecting/symbolising..., contributing to..., fostering..., showcasing...* — present participle phrases adding fake depth. Cut; state the fact.

**4. Generic Promotional Language** — *boasts a, vibrant, rich (figurative), profound, nestled, in the heart of, groundbreaking, renowned, breathtaking, stunning* — stock praise replaces a concrete reason to care. Name the benefit, mechanism, or proof; persuasive copy can remain persuasive.

**5. Vague Attributions** — *Industry reports, Observers have cited, Experts argue, Some critics argue, several sources* — opinions attributed to vague authorities. Name source, date, and claim.

**6. Formulaic "Challenges" Sections** — *Despite its... faces several challenges..., Despite these challenges, Future Outlook* — formulaic structure. Replace with specific facts: what changed, when, what was done.

**7. AI Vocabulary** — *Additionally, align with, crucial, delve, emphasising, enduring, enhance, fostering, garner, highlight (verb), interplay, intricate, key (adj), landscape (abstract), pivotal, showcase, tapestry (abstract), testament, underscore (verb), valuable, vibrant* — post-2023 high-frequency co-occurring words. Replace them when generic or imprecise; keep an accurate standard term when it is the clearest choice.

**8. Copula Avoidance** — *serves as/stands as/marks/represents [a], boasts/features/offers [a]* — elaborate substitutes for "is/are/has". Use the simple form.

**9. Negative Parallelisms** — *Not only...but..., It's not just about..., it's..., It's not merely...* — overused rhetorical structure. Collapse into a direct statement. Keep a contrast that names a real alternative the reader is weighing.

**10. Forced Rule of Three** — ideas padded, split, or merged to make a group of three. Three is a useful default when three real points fit; use fewer or more when the substance requires it.

**11. Elegant Variation** — repetition-penalty causes excessive synonym substitution (protagonist → main character → central figure → hero). Pick one term; use it consistently.

**12. False Ranges** — "From X to Y" where X and Y aren't on a meaningful scale. List the actual items.

**13. Mechanical Em Dash Use** — repeated or rhythmically identical em-dash breaks can feel generated. Em dashes are welcome as readable follow-on breaks; change them only when their use becomes clustered or mechanical, and preserve the author's established preference.

**14. Overuse of Boldface** — phrases emphasised mechanically. Remove bold from inline terms; reserve for critical warnings.

**15. Inline-Header Lists** — items starting with **Bolded Header:** text. Rewrite as prose or plain list items.

**16. Mechanical Heading Case** — heading case applied without regard to the project style. Follow the brand or publication convention; otherwise prefer sentence case.

**17. Decorative Emojis** — headings or bullets decorated by default. Follow the brand and platform; remove emojis that do not carry meaning.

**18. Quotation Style Drift** — mixed straight and curly quotation marks without a publishing reason. Follow the project typography consistently; do not normalise an intentional house style merely to look less AI-generated.

**19. Collaborative Artifacts** — *I hope this helps, Of course!, Certainly!, You're absolutely right!, Would you like..., let me know, here is a...* — chatbot framing pasted as content. Strip; start with the information.

**20. Knowledge-Cutoff Disclaimers** — *as of [date], Up to my last training update, While specific details are limited..., based on available information...* — strip disclaimer; state what is known with a source.

**21. Sycophantic Tone** — *Great question!, You're absolutely right!, That's an excellent point* — remove entirely. Start with the substantive response.

**22. Filler Phrases** — "In order to" → "To". "Due to the fact that" → "Because". "At this point in time" → "Now". "In the event that" → "If". "has the ability to" → "can". "It is important to note that" → cut.

**23. Excessive Hedging** — *could potentially possibly be argued, might have some effect; appears to… No source has yet been found… offered as…* — over-qualifying, within a phrase or stacked across sentences, often hedging an observation that needs none. Hedge the inference once with its basis, using the weakest accurate hedge: "may", "likely", "suggests".

**24. Generic Positive Conclusions** — *The future looks bright, Exciting times lie ahead, continue their journey toward excellence* — vague upbeat endings. Replace with a specific next fact: what happens next, when, by whom.

**25. Pre-emptive Disclaimers** — *offered as X, not as Y; This is not intended to…; To be clear, this does not…; This should not be read as…* — denies a reading the reader had not formed, usually after a hedge already did the work, and plants the idea it rejects. Delete it; if a misreading is likely, state the fact that prevents it.

**26. Self-framing** — *This statement is offered as…, carefully considered, grounded in a detailed understanding, robust assessment, comprehensive review* — describes the text's own status or the author's diligence instead of the subject. State the finding; let the evidence show the care.

**27. Hidden Actor** — *was considered, has been found, is offered, it was decided, it is noted* — agentless passive hides who searched, judged or decided, which weakens the claim. Name the actor ("we", the applicant, the council) when it matters to credibility; keep the passive when the actor is irrelevant.

## Example

**Before:**
> The new software update serves as a testament to the company's commitment to innovation. Moreover, it provides a seamless, intuitive, and powerful user experience — ensuring that users can accomplish their goals efficiently. It's not just an update, it's a revolution in how we think about productivity. Industry experts believe this will have a lasting impact on the entire sector, highlighting the company's pivotal role in the evolving technological landscape.

**After:**
> The software update adds batch processing, keyboard shortcuts, and offline mode.

Patterns hit: #1 "serves as a testament", #7 "Moreover"/"pivotal"/"evolving landscape", #10+#4 "seamless, intuitive, and powerful", #3 superficial "-ing", #9 "It's not just...it's...", #5 "Industry experts believe".

### Professional document

**Before:**
> The round-headed windows of the cottages appear to share the design vocabulary of the chapel. No source has yet been found that names the builder of the cottages. The link is therefore offered as an observation of shared character, not as an attribution.

**After:**
> The cottages repeat the chapel's round-headed windows at domestic scale. Neither the listing records nor the parish archive names their builder.

Patterns hit: #23 an observation hedged three times, #27 "has been found", #26 "offered as an observation", #25 "not as an attribution". The resemblance is stated as seen and the search as done, so the reader can draw the link.

## Reference

Adapted from [blader/humanizer](https://github.com/blader/humanizer) · [Wikipedia:Signs of AI writing](https://en.wikipedia.org/wiki/Wikipedia:Signs_of_AI_writing). Run `humanise-update-helper.sh check` for upstream updates.
