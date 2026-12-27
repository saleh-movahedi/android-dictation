# system-dictation

تبدیل گفتار به نوشتار به‌صورت آفلاین با موتور [tinyasr](https://github.com/dkaraush/tinyasr) (همان موتوری که تلگرام استفاده می‌کند).

دو رابط دارد:

- **اپ گرافیکی لینوکس** (Flutter): دانلود مدل، دیکته با متن زنده، تاریخچه و میان‌بر صفحه‌کلید.
- **خط فرمان `dictate`**: تبدیل فایل صوتی، ضبط با میکروفون، و فرمان `toggle` برای میان‌بر.

هسته در Rust نوشته شده و فقط بخش میکروفون به سیستم‌عامل وابسته است. ساختار برای ویندوز/مک/اندروید آماده است؛ فعلاً فقط لینوکس پیاده‌سازی شده.

## پیش‌نیازها

- Rust (نسخهٔ ۱٫۹۶ یا جدیدتر)
- `ffmpeg` برای خواندن فایل‌های صوتی
- `arecord` از بستهٔ `alsa-utils` برای میکروفون
- برای اپ گرافیکی: Flutter 3.38 و `libgtk-3-dev`

```bash
sudo apt install ffmpeg alsa-utils libgtk-3-dev
```

## ساخت

هسته و اپ با هم:

```bash
scripts/build-app.sh
```

این اسکریپت `target/release/libdictation.so` و `target/release/dictate` را کنار فایل اجرایی اپ کپی می‌کند.

## اپ گرافیکی

```bash
DICTATION_MODELS=$PWD/models app/build/linux/x64/release/bundle/system_dictation
```

- صفحهٔ **زبان‌ها**: بستهٔ زبان را از Hugging Face دانلود می‌کند (یک بار) و در پوشهٔ مدل ذخیره می‌کند. بعد از آن بدون اینترنت کار می‌کند.
- صفحهٔ **دیکته**: دکمهٔ میکروفون، متن زنده، کپی و پاک کردن.
- صفحهٔ **تاریخچه**: متن‌های قبلی.
- صفحهٔ **تنظیمات**: زبان، کپی خودکار، نصب میان‌بر، مسیرها.

پوشهٔ پیش‌فرض مدل‌ها: `~/.local/share/system-dictation/models`
(با متغیر `DICTATION_MODELS` عوض می‌شود.)

### میان‌بر صفحه‌کلید

در تنظیمات روی «نصب میان‌بر روی GNOME» بزنید. بعد از آن:

1. `Super+Alt+D` را بزنید؛ ضبط شروع می‌شود.
2. دوباره بزنید؛ ضبط تمام می‌شود و متن در کلیپ‌بورد کپی می‌شود.
3. در هر برنامه‌ای `Ctrl+V` بزنید.

روی GNOME Wayland چسباندن خودکار به نرم‌افزار سطح پایین و مجوز نیاز دارد؛ فعلاً متن خودکار کپی می‌شود و یک اعلان می‌آید.

## خط فرمان

```bash
target/release/dictate file samples/sample-fa-0.wav         # تبدیل فایل
target/release/dictate file samples/sample-fa-0.wav --timestamps
target/release/dictate mic                                  # ضبط؛ پایان با Enter
target/release/dictate mic --seconds 10
target/release/dictate toggle                               # معادل میان‌بر
```

گزینه‌ها:

- `--lang fa`: کد زبان بستهٔ مدل (پیش‌فرض `fa`)
- `--beam 4`: پهنای جست‌وجوی پاس نهایی. عدد کمتر سریع‌تر است
- `--models DIR`: پوشهٔ مدل‌ها (پیش‌فرض `models` یا `$DICTATION_MODELS`)
- `--no-para`: خاموش کردن مدل پاراگراف‌بندی

گرفتن مدل بدون اپ:

```bash
scripts/fetch-model.sh fa
```

## ساختار

- `src/lib.rs`: هسته. بارگذاری مدل، تبدیل فایل، جلسهٔ زندهٔ میکروفون
- `src/ffi.rs`: API سادهٔ C برای اپ Flutter (`libdictation.so`)
- `src/audio.rs`: خواندن فایل با ffmpeg و ضبط میکروفون (تنها بخش وابسته به سیستم‌عامل)
- `src/main.rs`: خط فرمان و فرمان `toggle`
- `app/`: اپ Flutter (لینوکس). `lib/api.dart` اتصال FFI است
- `app/tool/`: تست‌های کوچک بدون رابط گرافیکی (FFI، ضبط، دانلود مدل)
- `vendor/tinyasr/`: سورس کتابخانهٔ tinyasr (بدون فایل‌های مدل)
- `models/`: مدل فارسی، تشخیص سکوت، پاراگراف‌بندی و تشخیص زبان
- `samples/`: دو نمونهٔ صوتی فارسی با متن مرجع (از FLEURS)

تست‌های کوچک:

```bash
cd app
dart run tool/ffi_check.dart          # بارگذاری مدل و تبدیل یک فایل
dart run tool/session_check.dart      # شروع/توقف جلسهٔ میکروفون
dart run tool/download_check.dart /tmp/models   # دانلود مدل
```

## مجوز

کد و مدل‌های tinyasr با مجوز GPL-3.0-or-later هستند. این برنامه هم GPL-3.0-or-later است.
