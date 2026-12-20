import { resolveInput } from "@solara/core";
import { fromLegacyUrl } from "../legacy";
import { searchUrlPrefix, type Settings } from "../workspace/settings";

const asChromiumSeesIt = (url: string) => url.replace(/^[\u0000- ]+/, "").replace(/[\t\n\r]/g, "");

export function runsJavaScript(input: string, settings: Settings): boolean {
  const resolved = resolveInput(fromLegacyUrl(input.trim()), searchUrlPrefix(settings));
  return [input, resolved].some((url) => /^javascript:/i.test(asChromiumSeesIt(url)));
}
