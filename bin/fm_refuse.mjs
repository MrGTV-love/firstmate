// Semantic guard refusal formatting helper for Node ESM runtime modules.

const GUARD_ID_RE = /^(?:[a-z0-9][a-z0-9-]*|FM-[A-Z0-9-]+)$/;
const CTRL_RE = /[\x00-\x1f\x7f-\x9f]/g;

/**
 * Replace every control character (including newlines) with '?'.
 * @param {string} text
 * @returns {string}
 */
export function fmRefuseText(text) {
  return String(text).replace(CTRL_RE, "?");
}

/**
 * Format a semantic guard refusal and write it to stderr unless write === false.
 * @param {string} guardId
 * @param {string} message
 * @param {{ remedy?: string; write?: boolean }} [options]
 * @returns {string}
 */
export function fmRefuse(guardId, message, options) {
  if (typeof guardId !== "string" || !GUARD_ID_RE.test(guardId)) {
    throw new RangeError(`invalid guardId ${JSON.stringify(guardId)}: expected lowercase-kebab or FM-* identifier`);
  }
  let formatted = `REFUSED [${guardId}]: ${fmRefuseText(message)}`;
  if (options && options.remedy !== undefined && options.remedy !== null && options.remedy !== "") {
    formatted += `\nremedy: ${fmRefuseText(options.remedy)}`;
  }
  if (!options || options.write !== false) {
    process.stderr.write(`${formatted}\n`);
  }
  return formatted;
}

export { fmRefuse as fm_refuse };
