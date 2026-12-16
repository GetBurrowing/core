/**
 * The agent host's build identity: the git TREE id of services/agent-host the
 * running code was built from (`git rev-parse HEAD:services/agent-host`).
 *
 * The image build writes it to BUILD_TREE beside src/ (the Dockerfile's
 * AGENT_HOST_TREE build-arg), outside the git tree, so writing it changes no
 * tree id. A full_machine install copies the whole directory out of the
 * image, so the file travels with the code it names. The host reports it in
 * its hello as `build`; core compares it with the tree its own release was
 * cut with.
 *
 * Resolved from this module's directory, never the working directory: the
 * systemd unit and the container start the daemon from different places.
 */
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

/** /opt/burrow/agent-host/BUILD_TREE in an image: one level above src/. */
export const BUILD_TREE_PATH = resolve(import.meta.dir, "..", "BUILD_TREE");

export const UNKNOWN_BUILD = "unknown";

const TREE_ID = /^[0-9a-f]{40}$/;

/**
 * The tree id in `path`, or "unknown" when the file is missing, unreadable,
 * or holds anything but one 40-hex id (surrounding whitespace allowed).
 */
export function readBuildTree(path: string = BUILD_TREE_PATH): string {
  let text: string;
  try {
    text = readFileSync(path, "utf8");
  } catch {
    return UNKNOWN_BUILD;
  }
  const tree = text.trim();
  return TREE_ID.test(tree) ? tree : UNKNOWN_BUILD;
}
