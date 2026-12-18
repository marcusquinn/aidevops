// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {
  attachOAuthReauthHint,
  isOAuthImageAuthFailure,
  markOAuthImageAuthFailure,
  markOAuthImageRateLimit,
  refreshOAuthImageAccount,
  rotateOAuthImageAccount,
} from "./gpt-image-auth.mjs";
import { requestOAuthImage } from "./gpt-image-request.mjs";

async function retryOAuthRotatedAccount(auth, result, ctx) {
  if (auth.pinned) return { auth, result };
  const rotated = await rotateOAuthImageAccount(auth, ctx.options);
  if (!rotated) return { auth, result };
  await result.response.body?.cancel?.().catch(() => {});
  const retry = await requestOAuthImage(rotated, ctx.args, ctx.images, ctx.options.fetchImpl);
  if (retry.response.status === 429) {
    (ctx.options.markOAuthRateLimit || markOAuthImageRateLimit)(rotated, retry.response);
  } else if (isOAuthImageAuthFailure(retry)) {
    markOAuthImageAuthFailure(rotated, ctx.options);
  }
  return { auth: rotated, result: retry };
}

async function handleOAuthRateLimit(auth, result, ctx) {
  (ctx.options.markOAuthRateLimit || markOAuthImageRateLimit)(auth, result.response);
  return retryOAuthRotatedAccount(auth, result, ctx);
}

async function handleOAuthAuthFailure(auth, initialResult, ctx) {
  let activeAuth = auth;
  let result = initialResult;
  await result.response.body?.cancel?.().catch(() => {});

  const refreshed = await refreshOAuthImageAccount(auth, ctx.options);
  if (refreshed) {
    activeAuth = refreshed;
    result = await requestOAuthImage(refreshed, ctx.args, ctx.images, ctx.options.fetchImpl);
    if (result.response.status === 429) return handleOAuthRateLimit(refreshed, result, ctx);
    if (!isOAuthImageAuthFailure(result)) return { auth: refreshed, result };
    markOAuthImageAuthFailure(refreshed, ctx.options);
  } else if (auth.account?.status !== "auth-error") {
    markOAuthImageAuthFailure(auth, ctx.options);
  }

  const next = await retryOAuthRotatedAccount(activeAuth, result, ctx);
  if (isOAuthImageAuthFailure(next.result) && next.result.error) {
    attachOAuthReauthHint(next.result.error);
  }
  return next;
}

export async function requestWithOAuth(auth, args, images, options) {
  const ctx = { args, images, options };
  const result = await requestOAuthImage(auth, args, images, options.fetchImpl);
  if (result.response.status === 429) return handleOAuthRateLimit(auth, result, ctx);
  if (isOAuthImageAuthFailure(result)) return handleOAuthAuthFailure(auth, result, ctx);
  return { auth, result };
}
