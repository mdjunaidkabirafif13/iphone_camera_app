# iPhone Camera App (Samsung A05)

iPhone er moto UI soho Flutter camera app. **Phone-e kichu install korte hobe na** —
GitHub Actions cloud-e APK banay dibe, tumi sudhu download kore install korba.

## 📱 Phone-e Install (GitHub Actions)

1. GitHub repo-r **Actions** tab-e jao →
   https://github.com/mdjunaidkabirafif13/iphone_camera_app/actions
2. **Build APK** workflow-er latest run-e click koro
3. Niche **Artifacts → iphone-camera-apk** download koro (zip file)
4. Zip extract kore `app-debug.apk` phone-e pathao (USB / WhatsApp / Google Drive)
5. Phone-e APK te tap kore **Install** koro
   - Prothombar bolbe "Install from unknown sources" → **Allow** dao
6. App khulle Camera + Microphone + Photos permission **Allow** koro

> Ekhon **debug APK** banano hoy (installable). Play Store-e upload korte chaile release key lagbe.

## ✨ Ja ache ekhon

- iPhone-style dark UI, niche mode selector (Time-Lapse, Slo-Mo, Video, Photo, Portrait, Pano)
- Photo capture + 7 filter (Original, Vivid, Dramatic, Noir, Warmth, Cool, Vintage) — capture-er por apply hoy
- Video recording (gallery-te save hoy)
- Front/back camera switch, flash (Off/Auto/On)
- Pinch zoom + zoom slider (max 10x clamp)
- Tap-to-focus / tap-to-exposure
- Grid lines toggle, burst mode (Photo mode-e shutter long-press)

## ⚠️ Ja ekhono nai (honest list)

- **Video stabilization** — Flutter `camera` plugin diye hoyni; CameraX native code lagbe
- **Portrait blur / Panorama stitching / Slo-Mo slow playback** — mode button ache kintu asol effect nai, normal photo/video-i tule
- **HDR / Live Photo / ProRAW toggle** — settings-e ache kintu kaaj kare na (decorative)
- **AI enhance** — filter gulo simple color adjust; AI upscaling nai

## 💻 PC te run korte chaile (optional)

Flutter install kore:

```bash
flutter pub get
flutter create . --platforms=android --project-name iphone_camera_app --org com.example
# tarpor ci_assets/AndroidManifest.xml theke manifest copy koro
flutter build apk --debug
```

Phone USB diye connect kore `flutter run` o cholbe (USB debugging on kore).

## 📂 Structure

```
lib/main.dart                  # sob UI + camera logic (ek file-e)
ci_assets/AndroidManifest.xml  # CI build-e use kora manifest (permissions)
.github/workflows/build-apk.yml# GitHub Actions: push hoilei APK banay
```

## Samsung A05 note

- `ResolutionPreset.high` use kora hoyeche (50MP purata na, fast thakar jonno)
- Android 13+ hole `READ_MEDIA_*` permission manifest-e deya ache
