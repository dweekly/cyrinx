# Research spikes

These reports describe preregistered bench experiments. They are evidence for
roadmap decisions, not claims that a feature is integrated or generally
qualified.

- [Rank 5 Pixel/Mac sounding matrix — 2026-07-18](rank-5-pixel-mac-20260718.md)
- [Rank 5a capacity/predictor replay — 2026-07-18](rank-5a-capacity-predictor-20260718.md)
- [Spike 8d effective-SINR loading — 2026-07-18](spike-8d-effective-sinr-20260718.md)
- [C3-11 bootstrap bearer — 2026-11-30](c3-11-bootstrap-bearer-20261130.md): offline comparison of the legacy D-CSS control bearer with the RS(15,11) MFSK floor through simulated and recorded desk rooms, streaming chunk checks and false-acquisition corpora, the preregistered decision, why each candidate failed, how the deciding run differs from the earlier one, a post hoc symbol-duration exploration, and limits. (updated 2026-12-02; update when: C3-12 implements the selected bearer, a Rank 12 symbol-duration spike reports, or the comparison is repeated over the air)
- [Comparison 1: receive-side channel shortening against long guards — 2026-12-02](c1-channel-shortening-20261202.md): preregistered replay of retained desk recordings comparing short-guard frames decoded as they are, after a filter trained on the frame's own known symbols, and after a filter trained on an earlier known frame, against long-guard frames; blocks recovered by phone, guard and session, goodput counting the probe, decay with the age of the training, filter length, target window and regularization sensitivity, and what an integration would need. (updated 2026-12-02; update when: a live receiver runs the filter over the air, or the comparison is repeated in another room)
