# Changelog

## Unreleased

### Reading

- Read selected text through OpenAI, MLX Audio or Voicebox and switch services from the menu bar. Local reading works without a cloud key.
- Choose word or sentence highlighting. Preserve the opening highlight when returning to Brave and keep paused playback available in the mini player.
- Replay or save completed audio after stopping. Retry an interrupted reading from the beginning.

### Local services

- Show installation and model download progress. Reuse compatible shared Qwen files and recover a missing model revision when it can be verified.
- Offer runtime updates for older installations and keep models and voices during repair.
- Install UniDic Lite with Voicebox and verify Japanese text conversion before accepting the installation.

### Privacy and security

- Recheck Accessibility before sending more selected text and cancel pending selection reads when permission is lost.
- Apply the upstream HTTP and native resolver corrections during managed Python installation. Offer runtime updates for both local services even when their package versions already match.
- Add network and archive checks to managed Python entry points. Disable the automatic Open JTalk dictionary download.

[Return to Read Text](../README.md)
