Garage trial of quick turns between two still phones, a Pixel 7a and a Moto G, evening of 2026-12-24 local time (2026-12-25 UTC).

PROTOCOL.txt   the plan, written before the first attempt, with the two later additions marked. Copied unchanged. Clock times in it are local.
messages.csv   one row per attempted message, openings included: 176.
attempts.csv   one row per attempt: 20.
summary.csv    medians and ranges, computed from messages.csv.
sizes.txt      the drawn sizes and send times (bytes@milliseconds) of part 3; first the phone started first, then the other.

Builds. 7c51bb8c: feature/short-bulk, parts 1 to 5. 77296a0f: feature/open-floor-long-2 (PR 350), part 6. Both were merged locally with the held-conversation command of PR 305 and a command for scripted sends; those merges were not pushed.
Hashes of the installed apps (SHA-256):
  7c51bb8c  d212af38c9af0910c77b541192f5444101448cf1a4147c5c6f1a14568a4cc0ac
  77296a0f  728b65163554b90e646b7e7b2a12bd2066e97dbb2a7d5bc47625e8685dafc2b8

messages.csv
  message                    "opening", or the message's number on that phone
  role                       opener: lends the turns. second: the other phone. Decided anew in each attempt
  sent_at_s                  the app's send, in seconds from the moment the later of the two apps started
  right_after_receipt        part 2: sent the moment the one before was confirmed
  other_message_under_way    yes if a message of the other phone was unconfirmed at some time between this one's send and its receipt; for openings, nearly always
  first_sound_s              send to the phone's first sound after it, of any kind
  message_or_announcement_s  send to the first sound that carries this message or announces its long sounds
  arrived_s, receipt_s       send to arrival at the other app, and to the receipt at the sender
  times_announced_or_sent    how often that sound was sent; above 1 would be a repeat
  long_sounds, short_last_sounds, blocks_read, blocks_sent
                             long sounds of 11 blocks (4.224 s) and of 3 blocks (1.408 s), found by reading the receiver's recording again on a computer
All times are on one clock. The phones' clocks were aligned with their own recordings.

attempts.csv
  both_receipts_s            cold start: from the later app start until both openings were confirmed
  mac_load                   load average of the computer that ran the trial, at the start
  *_volume_before, _after    media volume steps read from the phone
  *_damaged_blocks           blocks of long sounds that the phone could not read, counted by the phone
  *_encoding_silence_ms      silence the player inserted while a sound was being encoded
  *_false_long_chirps_offline, *_short_chirps_given_up_offline
                             counted in the phone's recording afterwards, not by the phone

Not counted: the first starts of RQ-1 and RQ-2, refused because another program held the bench. No phone was touched. Both were run in full afterwards.
The recordings (2.1 GB) are not in the repository.
