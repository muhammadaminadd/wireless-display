# Wireless Display — 60 FPS Simsiz Ikkinchi Monitor (macOS → Windows / Brauzer)

<p align="center">
  <strong>Wi-Fi (5GHz) yoki LAN orqali istalgan Windows kompyuter, HP All-in-One, noutbuk yoki planshetni MacBook uchun haqiqiy 60 FPS simsiz ikkinchi monitor (Extended Display) sifatida ishlating.</strong>
</p>

<p align="center">
  <a href="README.md">🇺🇸 English</a> · <a href="README.uz.md"><strong>🇺🇿 O'zbekcha</strong></a>
</p>

---

## Asosiy imkoniyatlar

- **Haqiqiy simsiz virtual monitor (`CGVirtualDisplay`)**: macOS tizimida to'laqonli virtual ikkinchi ekran yaratadi — oynalarni bemalol ikkinchi ekranga surib o'tkazishingiz mumkin (yoki `-mirror` bilan asosiy ekranni nusxalash mumkin).
- **Apple GPU H.264 kodlash (`VideoToolbox`)**: **High Profile + CABAC**, B-frames o'chirilgan, 0-kechikish (0-latency), standart `30 Mbps` (60 Mbps gacha sozlanadi).
- **VSync-locked 60 Hz yozib olish (`ScreenCaptureKit`)**: NV12 Full-Range BT.709 rang aniqligi va minimal protsessor yuklamasi.
- **WebRTC UDP uzatish (`Pion WebRTC v4`)**: TCP kechikishlari (Head-of-Line blocking) yo'q, yo'qolgan paketlar **NACK** orqali ~3 ms da tiklanadi, **RTCP PLI/FIR** va **0 ms Playout-Delay** qo'llab-quvvatlanadi.
- **Qo'shimcha dastursiz ishlaydi**: Qabul qiluvchi kompyuterda faqat **Microsoft Edge** yoki **Google Chrome** brauzerini ochish kifoya — Direct D3D11 apparat tezlatgichi (Hardware Overlay) orqali 60 FPS ishlaydi.

---

## Talablar

- **MacBook (Yuboruvchi)**: macOS 13+ (Apple Silicon tavsiya etiladi), Xcode Command Line Tools (`swiftc`), Go 1.24+
- **Ikkinchi ekran (Qabul qiluvchi)**: Windows / Linux / macOS / Planshet — Microsoft Edge yoki Google Chrome
- **Tarmoq**: Ikkala qurilma bir xil Wi-Fi (5GHz tavsiya etiladi) yoki LAN tarmog'ida bo'lishi kerak

---

## O'rnatish va ishlatish

### Homebrew orqali (tavsiya)

```bash
brew install muhammadaminadd/tap/wireless-display
wireless-display
```

### Tayyor faylni yuklab olish (Xcode va Go kerak emas)

**Apple Silicon va Intel Mac** uchun universal binary (macOS 13+):

```bash
curl -L -o wireless-display.zip https://github.com/muhammadaminadd/wireless-display/releases/latest/download/wireless-display-macos-universal.zip
unzip wireless-display.zip && cd wireless-display
xattr -dr com.apple.quarantine .   # imzosiz binary'larni ishga tushirishga ruxsat
./mac-sender
```

Keyin quyidagi 3-qadamdan davom eting. Windows uchun native klient: [`hp-monitor.exe`](https://github.com/muhammadaminadd/wireless-display/releases/latest/download/hp-monitor.exe) (ixtiyoriy, brauzer o'zi yetarli).

### Manba koddan yig'ish

### 1. Yuklab olish va 1 ta buyruq bilan ishga tushirish (MacBook'da)

```bash
git clone https://github.com/MuhammadAminAD/wireless-display.git
cd wireless-display
./start.sh
```

`./start.sh` birinchi marta o'zi avtomatik build qiladi va **hech qanday qo'shimcha parametrsiz** eng optimal sozlamalar bilan (**1920×1080 @ 60 FPS, 30 Mbps H.264 High Profile, 0-latency WebRTC UDP, virtual ikkinchi ekran**) ishga tushiradi.

*(Alohida build qilish uchun `./build.sh`, to'g'ridan-to'g'ri ishga tushirish uchun `./dist/mac-sender` buyrug'idan foydalanishingiz mumkin.)*

> **Birinchi marta ishga tushirganda:** macOS *Screen Recording* ruxsatini so'rasa — **System Settings → Privacy & Security → Screen Recording** bo'limidan Terminal'ga ruxsat bering va `./start.sh` ni qayta ishga tushiring.

### 3. Windows (yoki boshqa qurilma) da ochish

Microsoft Edge yoki Chrome brauzerida terminalda chiqqan manzilni oching:

```text
http://<MacBook-IP>:48902
```

Ekranning istalgan joyiga bosing (yoki `F11`) — to'liq ekran rejimiga o'tadi.

### 4. Ekranlar joylashuvini sozlash

MacBook'da **System Settings → Displays** bo'limiga kirib, virtual monitorni chap/o'ng/yuqori/past tomonga joylashtiring.

---

## Windows Desktop'da 1 marta bosiladigan "Monitor ilovasi" yarligi (tavsiya)

Windows ish stolida o'ng tugma → **New → Shortcut** → manzilga quyidagini yozing:

```cmd
msedge.exe --kiosk http://<MacBook-IP>:48902 --edge-kiosk-type=fullscreen
```

Nomini **Wireless Monitor** deb saqlang. Bosishingiz bilan darhol 60 FPS to'liq ekran monitor rejimida ochiladi (`Alt + F4` bilan yopiladi).

---

## Sozlash parametrlari (CLI Flags)

| Parametr | Standart | Tavsif |
| :--- | :--- | :--- |
| `-width` | `1920` | Monitor kengligi (`640` – `3840`) |
| `-height` | `1080` | Monitor balandligi (`480` – `2160`) |
| `-fps` | `60` | Kadr chastotasi (`15` – `120`) |
| `-bitrate` | `30000000` | Video bitreyti bps da (`2000000` – `60000000`, standart 30 Mbps) |
| `-http-port` | `48902` | HTTP signaling va pleyer porti |
| `-mirror` | `false` | Virtual ekran o'rniga asosiy MacBook ekranini nusxalash |

Misollar:
```bash
# Kuchsizroq Wi-Fi uchun (15 Mbps)
./dist/mac-sender -bitrate 15000000

# 2K (1440p) @ 60 FPS
./dist/mac-sender -width 2560 -height 1440 -fps 60 -bitrate 45000000

# Asosiy ekranni nusxalash (Mirror)
./dist/mac-sender -mirror
```

---

## Klaviatura tugmalari (Brauzerda)

| Tugma | Vazifasi |
| :--- | :--- |
| `Click` / `F` / `F11` | To'liq ekran (Fullscreen) rejimi |
| `I` | Jonli statistika HUD (FPS, Mbps, Decode ms, Jitter, GPU decoder) |
| `K` | Kadrni darhol yangilash (Keyframe / IDR) |
| `R` | WebRTC ulanishini qayta tiklash |
| `Alt + F4` | Kiosk rejimidan chiqish |

---

## Muammolarni hal qilish

- **Qora ekran chiqsa**: MacBook'da `System Settings → Privacy & Security → Screen Recording` ichida Terminal yoqilganini tekshiring va Terminal'ni qayta oching.
- **Windows'dan ulanib bo'lmasa**: Ikkala qurilma bir xil Wi-Fi tarmog'ida ekanligini va macOS Firewall `mac-sender` ga ruxsat berganini tekshiring.
- **Tasvir qotsa**: 5 GHz Wi-Fi ga o'ting yoki bitreytni pasaytiring (`./dist/mac-sender -bitrate 15000000`).

---

## Litsenziya

[MIT License](LICENSE) — bemalol foydalaning, o'zgartiring va ulashing!
