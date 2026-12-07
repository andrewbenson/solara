export function jsLiteral(value) {
  return (JSON.stringify(value) ?? "undefined")
    .replace(/</g, "\\u003c")
    .replace(/>/g, "\\u003e")
    .replace(/\//g, "\\u002f")
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");
}

export function evalWithArgs(fn, ...args) {
  return `return (${fn.toString()})(...JSON.parse(${jsLiteral(JSON.stringify(args))}));`;
}
