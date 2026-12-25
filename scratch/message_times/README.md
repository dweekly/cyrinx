# How long a message takes, simulated

[`message_times.c`](message_times.c) connects two live links in one program and times one message, in simulated
time. It uses the formats that `SoundMessenger` uses. It is behind the simulated table in
[Add Cyrinx to your app](../../docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes).

Each end hears the other's samples directly, a chosen delay later. There is no echo, no noise and no loss, so this
says how long the turns and the sounds take, and nothing about whether a message survives a real room.

From the repository's top folder, on Linux or a Mac:

```sh
K=Sources/CCyrinx/kissfft
cc -O2 -std=gnu11 -Dkiss_fft_scalar=double -ISources/CCyrinx/include -ISources/CCyrinx -I$K \
  scratch/message_times/message_times.c Sources/CCyrinx/*.c $K/*.c -lm -lpthread -o /tmp/message_times
/tmp/message_times 10000 mac 30 17000 default 250
```

The arguments are the message's bytes, the sender (`mac` or `phone`), the number of runs, the seed, the control
sound (`default`, or `frame` for the 4-second one used until 2026-12-24) and the delay each way in milliseconds.
Each output line is one run.

[`results-2026-12-25-answer.csv`](results-2026-12-25-answer.csv), at commit `54b35f68`, is behind the table: 30 runs
for each size and sender with a 250 ms delay. A receipt there waits up to 0.2 seconds for the app's own answer, so that
both can share a sound. No app answers in this program, and 300 and 10,000 bytes are confirmed 0.06 to 0.07 seconds later than
just before.

[`results-2026-12-25-one-sound.csv`](results-2026-12-25-one-sound.csv), at commit `e893fa74`, holds the same runs before that. There the 300-byte and 10,000-byte messages carry their
announcement and the turn in their one data sound. 300 bytes were confirmed after 3.2 seconds instead of 4.8, and 10,000 after
5.8 from a Mac instead of 7.4 and 6.3 from a phone instead of 7.9. The 90-byte rows and the connecting times did not
change.

[`results-2026-12-25-dense.csv`](results-2026-12-25-dense.csv), at commit `6b4822c7`, holds the same runs just before
that change. Phones there send long messages in a denser sound, which this perfect path
always allows. For 10,000 bytes from a phone, arrival took 5.8 seconds instead of 18.7 and confirmation 7.9
instead of 20.8. The connecting times and the other five rows did not change.

[`results-2026-12-25.csv`](results-2026-12-25.csv), from earlier that day at commit `68feeabc`, holds 30 runs for each size and sender with
a 250 ms delay. An earlier commit that day, `4174124e`, had the same message times, but connecting took 13 to 35
seconds in 13 of the 180 runs. At `68feeabc` the longest took 12.7, and none of 1,000 more runs with other seeds
([`connecting-2026-12-25.csv`](connecting-2026-12-25.csv): `90 phone 250` from seeds 100000, 200000, 300000 and
400000, 250 runs each, in that order) took 13. [`results-2026-12-24.csv`](results-2026-12-24.csv)
is from before the 1.4-second data sound and the quicker turns: 10,000 bytes then took a median 10.2 seconds from a
Mac and 23.5 from a phone.
The seed was 7000 plus the bytes for a Mac, and one more for a phone. `connect_s` counts from when the second
end started. `arrive_s` and `confirm_s` count from when the sender was connected, which is when it sent.
