# Crystal Agentic Translator for macOS

Native SwiftUI desktop application for translating long-form `.txt` fiction with one shared model or separate controller and translation models. Supports LM Studio, vLLM, and GLM Coding Plan.

## Requirements

- macOS 14 or later
- Swift 6 toolchain (Xcode 16 or later)
- Access to LM Studio, a vLLM OpenAI-compatible server, or GLM Coding Plan

## Build and run

```sh
swift test
swift run CrystalTranslator
```

Create an ad-hoc-signed `.app` bundle and a ZIP archive:

```sh
./scripts/package-macos-app.sh
open dist/CrystalTranslator.app
```

The script also creates `dist/CrystalTranslator-macOS.zip`. To choose a different output directory, pass it as the first argument. It builds a release executable, copies it into the app bundle, applies an ad-hoc signature, and uses `ditto` to archive the bundle while preserving macOS metadata and executable permissions. This is for local use; Developer ID signing and notarization are not configured.

## Use

1. In **Settings**, select a service. LM Studio defaults to `http://127.0.0.1:1234`. For vLLM, enter a base URL such as `http://127.0.0.1:8000/v1` (`/v1` is added if absent). For a remote instance, use HTTPS or forward its port to localhost. Set the context budget to match the model's serving limit. Add an API key if your vLLM server requires one. GLM Coding Plan uses `glm-5.3-flash` and requires an API key.
2. Test the connection and choose a model. **Single model** shares the model and context budget across planning, scouting, translation, and review; temperatures remain configurable by role. **Dual model** lets you choose a separate translation model. With vLLM, the connection check lists the served model IDs and picks the sole model if the field is blank. If the server reports `max_model_len`, use the button next to the context field to adopt that value, or enter the length yourself.
3. Import one or more `.txt` files. The chapter list defaults to natural filename order (e.g. 2 before 10). You can sort by filename, modification time, or import order, then drag the left handles or use the arrow buttons to adjust it. A continuous work shares one glossary and produces output in chapter order. Multiple independent jobs enter the run queue in the displayed order.
4. Start the task. New jobs default to numbered batch translation and begin translating immediately. The app updates partial output as complete fragments pass validation. Pause/resume, review, editing, and retranslation are available in the app.

## Queue and activity

Tasks explicitly added to the run queue execute serially in FIFO order. A normal completion drains the queue. A user pause stops the drain and leaves remaining jobs queued until **Run Queue** is selected. Queue order is held in memory and does not survive relaunch. Job data and per-job `events.log` files are persisted. Selecting a job reloads its log. The compact window shows the persisted job status after relaunch until new live activity arrives. The main app uses one reusable window, which the compact window can reopen.

**Settings → Translation Workflow → 新任务翻译方式** applies to jobs created after the change. **直接分批翻译** sends numbered sentences with adjacent source text and matching glossary entries. It saves valid sentences, asks for missing or empty entries with their original IDs, and shrinks subsequent requests when necessary. A fragment is only assembled when every sentence has a valid translation. If recovery runs out, other fragments continue and the job reports the unresolved fragments. Run that job again to fill the gaps from its saved checkpoints. Local quality checks run by default. Enable **分批翻译后使用模型审校** to have the review model suggest revisions for the same fragment.

**先通读大纲** uses the outline, scouting, and cumulative story-memory workflow. Existing jobs resume in their original workflow. In outline mode, **逐句 JSON 翻译** enables sentence alignment and passes the numbered source and translation to the reviewer. Both workflows preserve paragraph breaks and indentation. A single line break inside an unfinished sentence may be treated as a text wrap.

**Settings → Translation Workflow → 模型请求并发上限** sets the maximum simultaneous model requests within a job from 1 to 16. Direct batches can overlap within one file and are exported in source order. In outline mode, independent outline reads, translations from different files, and independent reviews can overlap. Outline synthesis, scouting, and translation within a source file follow source order. The progress view shows up to three lines of recent reasoning, a limited live text preview, and structured results or saved translations when available.

Text normalization preserves source content after normalizing line endings, removing trailing line whitespace, and compressing runs of four or more blank lines to three. UTF-8/UTF-16 BOMs are honored; UTF-8, GB18030, Shift-JIS, and Windows-1252 are fallback decoders. New-task chunk size defaults to 8,192 characters. Short final chunks are retained as produced rather than rebalanced into earlier chunks.

For long novels, Settings allows chunks up to 32,768 characters, up to 8,192 characters of adjacent source text on each side, summaries up to 2,000 characters per chunk, and cumulative plot memory up to 16,384 characters. New jobs reduce chunk size and adjacent text when the configured context has less room after allowing for memory, prompts, and review.

Outline planning uses a compact schema with only essential fields (`title_zh`, `style.tone`, `style.dialogue`, `characters`, `terms`, and `rules`). When the request limit exceeds 1 and the source spans multiple windows, the controller reads a batch of windows concurrently and refines the accumulated outline in source order. Source-backed names and terms retain the first accepted translation. With a limit of 1, new outlines use sequential refinement. A single-window source needs one planning request. Completed drafts and merged windows are checkpointed so planning can resume after a pause. Explicit chapter, numbered-section, and divider markers are retained as source offsets and attached to translation chunks.

In **Settings → Model Parameters**, reasoning preferences follow the provider and model ID within each profile. Outline reading and synthesis can override the controller model's effort. LM Studio and compatible vLLM templates accept low, medium, and high effort. vLLM also offers an off setting on compatible templates and optional per-stage thinking-token budgets on servers configured for `thinking_token_budget`. A value of 0 uses the server default. GLM Coding Plan offers thinking on or off. vLLM empty completions and transient request failures can retry up to twice. If the generation reached its length limit without visible text, subsequent attempts request thinking off for that request.

## Persistence

Use **Save As** in **Settings** to create a named configuration from the current form, and use the picker to switch between saved configurations. Export each configuration as a separate JSON file for backup or sharing. Importing one adds a new configuration and leaves existing ones intact. API keys live in macOS Keychain per configuration and provider; copies and imported files do not carry keys. On upgrade, the previous settings become the default configuration and keep their existing Keychain entries. Switching configurations applies to the next task start; a running pipeline keeps its settings.

Open **Settings → Prompts → Edit System Prompt** to customize the role instructions for planning, scouting, translation, review, and memory compression independently. The app still supplies the source, context, and output requirements. Reset any role to its built-in prompt or leave its editor blank to use the default. Save the configuration to persist the overrides and include them in JSON exports.

Settings and resumable projects are stored in:

```text
~/Library/Application Support/CrystalAgenticTranslator/
  settings-profiles.json
  settings.json  # legacy file, if present
  jobs/<job-id>/
    job.json
    source/
    chunks/
    guide.json
    guide.md
    memory.md
    memory/<chunk-index>.md
    output/<file-index>-<source-name>.zh.txt
    events.log
  workspace-diary.jsonl
  workspace-diary.1.jsonl
  workspace-diary.2.jsonl
```

The local job directory is not synchronized to a server. Keep backups of original files and project data.

## Model API integration

The client uses LM Studio's documented native v1 management routes:

- `GET /api/v1/models`
- `POST /api/v1/models/load` with `model` and `context_length`
- `POST /api/v1/models/unload` with `instance_id`

LM Studio and vLLM use OpenAI-compatible streaming chat completions and JSON schema for controller tasks. vLLM discovery uses `GET /v1/models`. The vLLM context value guides planning windows. Chat requests leave the completion budget to vLLM, whose configured model length and generation settings govern both reasoning and final text. Use a vLLM chat model with a chat template and structured output support. GLM uses the configured Coding Plan URL prefix, Bearer authentication, and JSON-object response mode. With LM Studio dual-model `swap` scheduling, the app unloads only the configured counterpart model instances. In single-model mode it reuses the shared loaded instance, provided it has sufficient context.

Plain HTTP is accepted only for loopback hosts; remote servers must use HTTPS. Base URLs containing embedded credentials, a query, or a fragment are rejected. The workspace diary records operational statuses and errors with timestamps, rotates its JSONL files, and redacts credential patterns.

Official documentation:

- [LM Studio REST API](https://lmstudio.ai/docs/developer/rest)
- [List models](https://lmstudio.ai/docs/developer/rest/list)
- [Load a model](https://lmstudio.ai/docs/developer/rest/load)
- [Unload a model](https://lmstudio.ai/docs/developer/rest/unload)
- [Chat completions](https://lmstudio.ai/docs/developer/openai-compat/chat-completions)
- [Structured output](https://lmstudio.ai/docs/developer/openai-compat/structured-output)
- [vLLM OpenAI-compatible server](https://docs.vllm.ai/en/stable/serving/online_serving/)
- [GLM Coding Plan quick start](https://docs.bigmodel.cn/cn/coding-plan/quick-start)
- [GLM-5.3-Flash](https://docs.bigmodel.cn/cn/guide/models/vlm/glm-5.3-flash)


## CI

`.github/workflows/macos.yml` runs the regression suite on macOS, packages the app, and uploads `CrystalTranslator-macOS.zip` for pushes, pull requests, and manual runs. The ZIP preserves the app bundle's executable permissions when downloaded.

## Verification boundary

Automated tests use controlled in-process transports. They validate request paths/payloads and pipeline state transitions without a live LM Studio process or real model inference. Model quality, long-context behavior, live model loading, and real-world QA thresholds remain unverified and should be evaluated on representative books before relying on unattended output. Pending queue order is not persisted across app relaunch, and Developer ID signing/notarization are not configured.
