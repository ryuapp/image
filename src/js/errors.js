// Keep expected failures distinguishable from bugs without modifying native errors.
const kinds = new WeakMap();

function record(error, kind) {
  kinds.set(error, kind);
  return error;
}

export const invalidImage = (message) => record(new Error(message), "invalid");
export const invalidOption = (message) => record(new TypeError(message), "option");
export const unsupportedFormat = (message) => record(new TypeError(message), "unsupported");
export const exceedsLimit = (message) => record(new RangeError(message), "limit");
export const errorKind = (error) => kinds.get(error);

export function unsupportedEncoding(index) {
  const reason = ["JPEG DNL", "Predictive JPEG", "Arithmetic JPEG", "Hierarchical JPEG"][index];
  return unsupportedFormat(reason + " is unsupported");
}
