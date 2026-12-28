import { soundLimit, soundSession } from "./nightSound";
import { limitPlayerVolume, readPlayerVolume } from "./playerVolume";
import { viewerLocal } from "./viewerLocal";

// Apply saved mute and volume before the browser first opens a local file or recording.
export function localVideoSound(video: HTMLVideoElement, control: HTMLElement, live: () => boolean) {
  const sound = soundSession(viewerLocal("night-sound"), update);
  const saved = readPlayerVolume();
  const volume = limitPlayerVolume(video, soundLimit(sound.state()), saved?.volume);
  if (saved?.muted === true) video.muted = true;
  function update() {
    if (!live()) return;
    volume.refresh(soundLimit(sound.state()));
    control.hidden = !sound.current() || !volume.available();
    const mode = sound.choice() === "auto" ? "Schedule" : sound.choice() === "on" ? "On" : "Off";
    control.textContent = "Night sound · " + mode + " · " + Math.round(volume.limit() * 100) + "% limit";
  }
  const choose = () => {
    if (live() && !control.hidden && volume.available())
      sound.choose(sound.choice() === "auto" ? "on" : sound.choice() === "on" ? "off" : "auto");
  };
  update();
  control.addEventListener("click", choose);
  video.addEventListener("volumechange", volume.observed);
  video.addEventListener("play", sound.refresh);
  return () => {
    control.removeEventListener("click", choose);
    video.removeEventListener("volumechange", volume.observed);
    video.removeEventListener("play", sound.refresh);
    sound.dispose();
    volume.dispose();
  };
}
