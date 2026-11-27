Channel artwork: alpha orange, beta light blue, stable white.

Generated with OpenAI image generation from the existing icon reference (Camera Board and Chatbug are new objects). The three crops retain the generated composition; generative edits are not pixel-identical masks. Sources live here so builds remain self-contained. Set RELEASE_CHANNEL=alpha|beta|stable to select artwork, or use the existing app channel flags. This selects artwork only; it does not introduce separate app identities.

Validation (19 November 2026): all three icon selectors, channel colours, conflicting flags and shell syntax pass. Only Camera Board and Video Prompter Alpha receive full builds and local installation in this task. Other app builds and live platform appearance were not run. Original stable resources remain preserved; build packaging uses the selected channel source.
