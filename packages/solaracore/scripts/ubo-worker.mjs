import { deserialize } from './s14e-serializer.js';
import { unpackSnapshot } from './ubo-snapshot.js';

self.onmessage = async ({ data }) => {
  try {
    const response = await fetch('/filters.gz');
    const bytes = await response.arrayBuffer();
    const hash = await crypto.subtle.digest('SHA-256', bytes);
    if (btoa(String.fromCharCode(...new Uint8Array(hash))) !== data) return postMessage(null);
    const stream = new Response(bytes).body.pipeThrough(new DecompressionStream('gzip'));
    const snapshot = unpackSnapshot(new Uint8Array(await new Response(stream).arrayBuffer()), deserialize);
    const [net, extended] = snapshot;
    if (!extended?.cosmetic?.specificFilters || !extended.scriptlets ||
        !extended.httpHeaders || !extended.html) return postMessage(null);
    postMessage(snapshot, [
      net.filterData.buffer, net.urlTokenizer.buffer, net.bidiTrie.buf32.buffer,
      net.destHNTrieContainer.buf32.buffer, net.origHNTrieContainer.buf32.buffer,
    ]);
  } catch {
    postMessage(null);
  }
};
