import assert from 'node:assert/strict';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';

test('getPassword falls back without logging native result text', async (t) => {
  const { outputFiles } = await build({
    entryPoints: [fileURLToPath(new URL('../../../apps/browser/test-fixtures/modules/solaracore/passwords.ts', import.meta.url))],
    bundle: true,
    format: 'esm',
    platform: 'node',
    write: false,
    plugins: [{
      name: 'native-module-fixture',
      setup(builder) {
        builder.onResolve({ filter: /^expo-modules-core$/ }, () => ({
          path: 'expo-modules-core',
          namespace: 'native-module-fixture',
        }));
        builder.onLoad({ filter: /.*/, namespace: 'native-module-fixture' }, () => ({
          contents: `
            export const requireNativeModule = () => ({ getPassword: async () => ({ error: "native fixture text" }) });
            export const requireOptionalNativeModule = () => null;
          `,
        }));
      },
    }],
  });
  const { getPassword } = await import(`data:text/javascript;base64,${Buffer.from(outputFiles[0].contents).toString('base64')}`);
  const warn = t.mock.method(console, 'warn', () => {});

  assert.equal(await getPassword('fixture', 'https://example.test', 'fixture'), null);
  assert.deepEqual(warn.mock.calls.map(({ arguments: args }) => args), [['[cef] native call failed']]);
});
