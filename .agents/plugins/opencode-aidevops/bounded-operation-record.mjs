// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { boundedInteger } from "./bounded-operation-values.mjs";

/** Build the initial in-memory record for a bounded interactive operation. */
export function createOperationRecord({ id, owner, cwd, args, restorationOn, startedAt, killGraceMs }) {
  return {
    id,
    owner,
    cwd,
    command: [...args.command],
    restorationCommand: args.restorationCommand ? [...args.restorationCommand] : null,
    restorationOn,
    budgetMs: boundedInteger(args.budgetMs, 15 * 60 * 1000, 10, 24 * 60 * 60 * 1000),
    progressIntervalMs: boundedInteger(args.progressIntervalMs, 15 * 60 * 1000, 10, 60 * 60 * 1000),
    restorationBudgetMs: boundedInteger(args.restorationBudgetMs, 60 * 1000, 10, 10 * 60 * 1000),
    killGraceMs: boundedInteger(args.killGraceMs, killGraceMs, 10, 300 * 1000),
    startedAt,
    state: "starting",
    disposition: "running",
    processExit: null,
    processSignal: "",
    terminationCause: "",
    commandStarted: false,
    supervisorRuntime: "",
    nestedProcessGroups: 0,
    attributionComplete: null,
    postExitDescendantsTerminated: false,
    restorationState: args.restorationCommand ? "pending" : "not_required",
    restorationExit: null,
    restorationTerminationCause: "",
    restorationDisposition: "running",
    restorationSignal: "",
    restorationCommandStarted: false,
    lastMeaningfulProgressAt: null,
    progressEvents: 0,
    progressRemainder: "",
    output: [],
    outputBytes: 0,
    outputTruncated: false,
    outputID: "",
    ownerDeleted: false,
    supervisorIdentity: "",
    child: null,
    childExited: false,
    restorationChild: null,
    restorationChildExited: false,
    restorationTimer: null,
    budgetTimer: null,
    killTimer: null,
    statusWaiters: new Set(),
  };
}
