import { realpathSync } from "node:fs";
import { resolve } from "node:path";
import { spawn } from "node:child_process";
import { contextDirectory, shellCommand, setupToolExecuteBefore } from "./lib/fm-opencode2.js";

// PreToolUse seatbelt for OpenCode: the vault guard
// (bin/fm-vault-pretool-check.sh, docs/vault-guard.md) denies infisical
// commands that would print secret VALUES into the transcript. This plugin is
// the primary/secondmate-home transport; a task worker stands down here and
// gets the same check from the plugin bin/fm-spawn.sh writes into its worktree.
// It mirrors fm-primary-cd-check.js, calling the vault-guard owner instead of
// the cd-guard one, and blocks by throwing exactly like the sibling plugins.

function runProcess(command, args) {
  return new Promise((resolvePromise) => {
    const child = spawn(command, args, { stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString();
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolvePromise({ code: 0, stdout: "", stderr: "" }));
    child.on("close", (code) => resolvePromise({ code: code ?? 0, stdout, stderr }));
  });
}

function runVaultCheck(root, command) {
  const checker = `${root}/bin/fm-vault-pretool-check.sh`;
  return process.platform === "win32"
    ? runProcess("bash", [checker, "--command", command])
    : runProcess(checker, ["--command", command]);
}

async function resolveRoot(anchor) {
  if (!anchor) return "";
  const result = await runProcess("git", ["-C", anchor, "rev-parse", "--show-toplevel"]);
  const root = result.stdout.trim();
  if (result.code === 0 && root) return root;
  try {
    return realpathSync(anchor);
  } catch {
    return resolve(anchor);
  }
}

export const FmPrimaryVaultCheck = async ({ directory, worktree }) => {
  if (process.env.FM_TASK_ID) return {};
  const root = worktree ? (() => {
    try {
      return realpathSync(worktree);
    } catch {
      return resolve(worktree);
    }
  })() : await resolveRoot(directory);

  return {
    "tool.execute.before": async (input, output) => {
      if (!root || input?.tool !== "bash") return;
      const command = output?.args?.command;
      if (!command || typeof command !== "string") return;

      const result = await runVaultCheck(root, command);
      if (result.code !== 2) return;

      const reason = result.stderr.trim() || "denied by the vault-guard PreToolUse seatbelt";
      throw new Error(reason);
    },
  };
};

function installVaultCheck(ctx) {
  const anchor = contextDirectory(ctx);
  let rootPromise = null;
  const getRoot = () => (rootPromise ??= resolveRoot(anchor));
  setupToolExecuteBefore(ctx, async (event) => {
    const command = shellCommand(event);
    if (!command) return;
    const root = await getRoot();
    if (!root) return;

    const result = await runVaultCheck(root, command);
    if (result.code !== 2) return;

    const reason = result.stderr.trim() || "denied by the vault-guard PreToolUse seatbelt";
    throw new Error(reason);
  });
}

export default {
  id: "fm.primary.vault-check",
  server: FmPrimaryVaultCheck,
  setup(ctx) {
    if (process.env.FM_TASK_ID) return;
    installVaultCheck(ctx);
  },
};
