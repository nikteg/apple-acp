# apple-acp

A small [ACP](https://agentclientprotocol.com) agent that answers with Apple's Foundation Models, so tools such as T3 Code can use Apple Intelligence's on-device model as a provider. It is meant for light tasks such as thread title generation, not as a coding agent: the model is small, has a short context window and has no tools.

## Requirements

- Apple Silicon Mac on macOS 27 or later, with Xcode
- Apple Intelligence turned on in System Settings, with the model downloaded. The Mac language and the Siri language must match, or Apple Intelligence doesn't appear.

## Build and install

```sh
make install   # builds and copies to ~/.local/bin/apple-acp
make status    # prints whether the model is available
```

In T3 Code: Add provider -> Local ACP command -> `~/.local/bin/apple-acp`. Then choose it as the title generation model.

## Options

- `--model ondevice` (default) or `--model pcc` for Private Cloud Compute. Also settable with `APPLE_ACP_MODEL`.
- `--status` prints model availability and exits.
- `APPLE_ACP_LOG=1` logs every incoming request, prompts included, to `~/Library/Logs/apple-acp.log`.

## How it handles T3 Code

- **Title requests** (recognised by T3 Code's title prompt) are answered with a short, focused prompt and guided generation, returning `{"title", "needsRefinement"}` JSON. T3 Code's own title rules include example titles that the small model copies otherwise.
- **Chat requests**: only the text inside `<user_request>` is sent to the model. T3 Code's agent instructions around it are dropped, since the model repeats them instead of answering.
- While the model is unavailable, prompts fail with an error, so no error text ends up as a title.
