# Memory engine

## Two kinds of memory

| | Short-term context | Long-term memory |
|---|---|---|
| Where | RAM (`Assistant.history`) | `memory.sqlite`, table `memories` |
| Contents | Last 12 user turns with replies and tool results | Preferences, profile, projects, decisions, workflows, facts |
| Lifetime | Until the app quits | Until the user deletes it |
| How it reaches the model | Message history | System prompt (see below) |

Every user and assistant message is also written to the `messages` table (session, role, content, time) as conversation history.

## Schema

```sql
memories(id, category, content, source, created_at, updated_at, embedding BLOB)
messages(id, session, role, content, created_at)
```

- `category`: `preference | profile | project | decision | workflow | fact`
- `source`: where the memory came from (`voz`, `cli`, `correção: voz`, ...). Shown to the model so answers can cite it.
- `embedding`: sentence vector from Apple's on-device `NLEmbedding.sentenceEmbedding(for: .portuguese)`. No model download, no network.

## Retrieval

For each request the system prompt gets:
1. **Pinned:** every `preference` and `profile` item.
2. **Related:** up to 4 items scoring ≥ 0.55, where score = max(cosine similarity, lexical overlap of words longer than 3 letters).

The prompt states that these facts are about the **user**. Without that line the 2b model sometimes took them as its own.

## Tools

| Tool | Effect | Risk |
|---|---|---|
| `remember(content, category)` | Adds a memory; exact duplicates only refresh the timestamp | safe |
| `recall(query)` | Semantic search; returns id, category, content, source | safe |
| `correct_memory(id, content)` | Replaces content and records the correction source | safe |
| `forget(id)` | Deletes; the approval dialog shows the memory's text | confirm |

CLI: `jarvisctl memory list | add "..." [category] | search "..." | delete <id>`.

## Verified

- Unit tests: add/search/correct/delete and de-duplication (`macos/Tests/JarvisCoreTests`; the Windows port has the same checks in `windows/tests`).
- End to end, in a separate test data folder: "Lembre-se de que eu prefiro que você me chame de chefe e que meu café é sem açúcar." → `remember` saved #1 (profile). In a **new process** with empty history, "Como eu gosto do meu café?" → "O seu café é sem açúcar." and, on the 9b model, "Qual é o meu apelido?" → "Seu apelido é Chefe."

## Next steps

- Extraction after each conversation (OpenJarvis `memory/extractor.py` pattern) instead of relying only on explicit `remember`
- Summarizing older conversations into `decision`/`project` memories; FTS5 index once memory grows
- Memory browser in the app: review, edit, delete with a single click
