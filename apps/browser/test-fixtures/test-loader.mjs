import { registerHooks } from "node:module";

globalThis.__DEV__ ??= false;

const fakes = new Map([
  ...["shell", "solaracore", "settings", "store", "sync", "import"].map(name => [`@solara/${name}`, new URL(`./modules/${name}/index.ts`, import.meta.url).href]),
  ["zustand", new URL("./modules/store/vanilla.ts", import.meta.url).href],
  ["@solara/core", new URL("../../../packages/core/src/index.ts", import.meta.url).href],
  ["expo-modules-core", new URL("./test-native/expo.ts", import.meta.url).href],
  ["react-native", new URL("./test-native/reactNative.ts", import.meta.url).href],
]);

registerHooks({
  resolve(specifier, context, next) {
    if (fakes.has(specifier)) return { url: fakes.get(specifier), shortCircuit: true };
    try {
      return next(specifier, context);
    } catch (error) {
      if (specifier.startsWith(".")) {
        for (const ext of [".ts"]) {
          try {
            return next(specifier + ext, context);
          } catch {}
        }
      }
      throw error;
    }
  },
});
