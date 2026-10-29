# Experimental coaching

Coaching is optional and hidden by default. It uses a separately installed Claude Code CLI and can send meeting text to that CLI’s configured provider. Ordinary recording and transcription do not require it.

## Enable the feature

Coaching and its pre-call context controls are hidden by default, including Claude settings. The app also refuses to activate coaching while the flag is off. To opt in on your own Mac, quit Ears, run:

```sh
defaults write com.jonathan.ears EarsCoachingEnabled -bool true
```

Then relaunch Ears. To hide it again, quit and run `defaults delete com.jonathan.ears EarsCoachingEnabled`. This preference stays on your Mac and is not packaged into the app you share. Enabling the feature still requires per-session consent; hiding it preserves existing saved context and coaching results.

## Context

Choose **Context…** before recording for a one-session draft or a reusable saved template. Context is stored locally with the meeting and is excluded from transcript exports. Deleting a template does not remove snapshots stored with earlier meetings. Context does not change local transcription.

## Coaching and data sharing

Live and post-call coaching requires a separately installed and authenticated Claude Code CLI. In Settings, choose its executable path and optionally enter a model alias or full model ID. Leaving the model empty uses the CLI default. Ears stores no model-provider credentials.

Coaching is off by default for each session. Enabling it explicitly sends only the applied call context and finalized transcript text, timestamps, source channel, and speaker labels through Claude Code to the model provider configured for that CLI. Audio, interim transcript hypotheses, diagnostics, repository files, and unrelated local files are not sent. The CLI runs in non-interactive safe/restricted mode with tools, plugins, hooks, MCP servers, project instructions, and session persistence disabled; prompt content is delivered through standard input rather than command arguments.

Starting the next meeting lets the previous meeting’s enabled post-call coaching finish and save to that meeting. Coaching remains off by default for the new meeting. Select the previous meeting from History to pause, disable, or clear its pending coaching.

**Pause** queues finalized transcript moments and catches up after resume. **Disable** stops requests and suppresses automatic post-call analysis while retaining results already saved with the session. **Clear Coaching Data** cancels work and removes consent, suggestions, analysis, and provider state without deleting the transcript or applied context. Re-enabling or regenerating after Clear requires consent again. Deleting a session deletes its coaching record, while every transcript export continues to omit coaching data. Remote retention follows the user's Claude Code backend and provider settings.

When several people share the microphone, rename your own speaker **Me** before using post-call coaching.
