- **Stopping, closing and restarting audio loses less and reports more**
  (#219). Tested with fake devices; not yet run on a phone or over the air.
  - A frame that ends just before `stop()` is now decoded, on the Mac, the
    iPhone and Android. It used to be dropped, because the receiver was still
    waiting for the samples after it.
  - The Mac and iPhone link keeps the speakers chosen while it runs when it
    restarts, cancels unsent messages with an event each when it closes, and no
    longer turns the difference between two microphones' clocks into a made-up
    number of missing samples. Its report counts every overload; several close
    together counted as one.
  - The Mac link follows the default device only in the direction it uses, so
    changing the microphone no longer interrupts a device that is only sending.
  - On Android a message given to `TransmitStream.send` while the stream stops
    is refused, instead of being accepted and never sent.
- **What could not be measured is no longer reported as clean.**
  `AcousticCalibration.calculateTHD` returns NaN when it cannot measure the
  distortion; it returned 0, the best possible value, so the gain search could
  settle on a capture it could not judge. `VDSPPHY.demodulateOFDM` throws when
  no length matches the one expected; it returned data of another length.
- **The bench ranging tools say when a distance may rest on an echo** (#240).
  Direct sound under half as strong as an echo was missed the same way in every
  chirp, so a wrong distance looked precise.
- **The Mac's `cyrinx-air-send` and `cyrinx-air-receive` tools** decode a
  recording that ends right after a frame, stop with an error when the link
  fails, and refuse an output directory that already holds a run.
