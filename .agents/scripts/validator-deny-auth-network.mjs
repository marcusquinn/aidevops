// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// Installed in isolated provider test processes, their Node children and
// old baseline tests that predate the auth fixture.
import { Socket } from "node:net";

Socket.prototype.connect = function denyProviderConnection() {
  throw new Error("Provider test attempted an unstubbed connection");
};
