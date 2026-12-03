*Archived as sent. The statement it names, `docs/reviews/PROBLEM_STATEMENT_2026-12-02.md`, now lives beside this file as [PROBLEM_STATEMENT.md](PROBLEM_STATEMENT.md).*

You are one of two outside reviewers from different model families (the other is from a different lab); the author of the document you are reviewing is a third model, acting as coordinator for the repository's owner. Your job is to give the owner the best technical advice you can on what to do next, and to break the author's reasoning where it is weak. Do not be polite about it. Do not defer to the author's proposed plan.

You are in a read-only checkout of the Cyrinx repository: an acoustic data-over-sound modem (speaker to microphone, phone to laptop and back), with a C core, Swift and Kotlin bindings, streaming audio adapters, a session layer and a chat client.

Read first, in full: `docs/reviews/PROBLEM_STATEMENT_2026-12-02.md`. It states the owner's goal ("a system that has high performance in a wide range of acoustic environments"), where the project stands, what has and has not been shown, the feedback received, the trade-offs as the author sees them, a proposed order of work, and eight questions.

Then read whatever you need to check it and to answer well. The statement lists where to look; at minimum read `docs/research/desk-distance-2026-11-30.md`, `docs/spikes/c3-11-bootstrap-bearer-20261130.md`, `docs/NEGATIVE_FINDINGS.md`, `ROADMAP.md` (the measured 2.0 state and ranks 5, 6 and 8 to 10), `docs/DESK_PROFILES.md`, `docs/CONTROL_BEARER.md`, `docs/MEASUREMENTS.md`, and skim `docs/research/` (the range ladder, the simulation exploration, the literature review). Look at the code where a claim turns on it (`Sources/CCyrinx/`). You cannot run commands that change anything and you have no audio hardware; say which of your claims rest on reading and which on general knowledge. If you can search the web, use it for the acoustic-communication literature (aerial and underwater acoustic modems, data-over-sound products, OFDM versus single-carrier versus spread spectrum in long-delay-spread channels, channel sounding and link adaptation) and give each source's publisher URL; the author will verify citations before relaying them, so mark anything you are recalling and have not just looked up.

Take as much time and depth as the problem deserves. This is a strategy question for a real project, not a quick review.

Answer in this structure:

1. **Verdict on the diagnosis** (answer first, in two or three sentences): is the statement's account of where the project stands and why right? Then: factual errors or overstatements you found in the statement, with file and line where you can; and the most important thing it misses.
2. **Why this system would fail in a room or on a device it has not seen**: your ranked list of the likely failure mechanisms, each with what in the repository or the literature makes you think so, and how to test for it cheaply.
3. **Architecture**: what physical-layer and control-channel design you would bet on for robustness across rooms and devices at these bandwidths through phone and laptop transducers, and why; what you would keep, change and drop from what exists. Be concrete (waveform, guard or equalizer strategy, synchronization, coding, diversity, adaptation loop). Where there is a real fork, name the options with short memorable names and say which you would pick and what evidence would change your mind.
4. **Avoiding overfitting**: a corpus and evaluation design that would actually detect it with the least human effort: how many rooms, devices, distances; what to record; how to split; what to preregister; what role simulation and measured impulse responses can play and how to validate the simulator.
5. **The session layer**: whether landing it with ten open findings was right, and the cheapest route to real confidence in it.
6. **Order of work**: the first five things you would do, in order, each with what it produces and what would count as done; and what on the author's list you would not do, or not yet.
7. **What "launch" should mean**: the smallest honest claim 3.0 could make and the evidence it needs.
8. **Answers to any of the statement's eight questions not covered above**, briefly.
9. **The three changes you would make first.**

Plain English first, rigor underneath. Label each recommendation as resting on (a) something you read in this repository, (b) published work you can cite, or (c) your judgement.
