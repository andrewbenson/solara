import { nativeOwnsWorkspace, nativeWrite } from "./nativeStore";
import { asSyncOrigin } from "./syncOrigin";

export function fromSync<T>(apply: () => T): T {
  const native = nativeOwnsWorkspace();
  return asSyncOrigin(() => {
    if (native) nativeWrite({ name: "beginFromSync", args: [] });
    try {
      return apply();
    } finally {
      if (native) nativeWrite({ name: "endFromSync", args: [] });
    }
  });
}
