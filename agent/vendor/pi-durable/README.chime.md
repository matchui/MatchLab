# pi-durable, vendored for Chime

Upstream: `earendil-works/pi`, `packages/durable`, at tag `v1.1.0`
(the version the app runs). This copy exists because conversation
deletion needed a new commit-protocol write kind, which cannot be added
from outside the package.

## Chime changes on top of v1.1.0

- `conversation.delete` storage write: tombstones a conversation.
  Conversation-scoped reads treat it as absent; the global entry address
  still resolves so live forks keep inherited history; recreating a
  tombstoned conversation starts it empty; tombstoned IDs are never
  reminted. Implemented in all three backends (memory, JSONL, SQLite
  via a v2 migration), with conformance coverage.
- `Tx.deleteConversation()` / `Harness.deleteConversation()`: the
  commit-line API. Rejects unknown conversations and conversations
  with live tasks or unsettled submissions.
- Spec, changelog, and tests updated alongside.

Build-only (not behavior): a local `tsconfig.base.json` (copied from
the monorepo root), dependency pins to the app's locked 1.1.0 set,
and `typescript`/`@types/node` dev dependencies.

## Rebuilding

```sh
cd mobile/agent/vendor/pi-durable
npm install
npm run build     # emits dist/, which is committed
npx vitest --run test/memory-storage.test.ts test/jsonl-storage.test.ts \
  test/sqlite-storage.test.ts test/session-tables.test.ts \
  test/harness-conversations.test.ts
rm -rf node_modules   # required: a vendor node_modules makes esbuild
                      # bundle duplicate copies of chord/typebox into agent.js
```

The app consumes this copy through a `file:` dependency and bundles
`dist/` into the agent script, so rebuild after every source change.

## Upstreaming

The deletion change is shaped as an upstream PR: minimal diff in
upstream style, spec paragraph, changelog entry, and conformance
coverage. Once upstream ships it, delete this directory and return
the dependency to the registry version.
