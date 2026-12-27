// Language packs of TelegramMessenger/TinyASR, with display names and sizes.
class Pack {
  final String id;
  final String label;
  final List<String> languages;
  final double mb;

  const Pack(this.id, this.label, this.languages, this.mb);
}

const packs = <Pack>[
  Pack('fa', 'فارسی', ['fa'], 35.8),
];

const langNames = <String, String>{
  'fa': 'فارسی',
  'en': 'انگلیسی',
  'ar': 'عربی',
  'tr': 'ترکی',
  'az': 'آذری',
  'fr': 'فرانسه',
  'de': 'آلمانی',
  'es': 'اسپانیایی',
  'it': 'ایتالیایی',
  'pt': 'پرتغالی',
  'ru': 'روسی',
  'uk': 'اوکراینی',
  'zh': 'چینی',
  'ja': 'ژاپنی',
  'ko': 'کره‌ای',
  'he': 'عبری',
  'hi': 'هندی',
  'mr': 'مراتی',
  'ur': 'اردو',
  'nl': 'هلندی',
  'sv': 'سوئدی',
  'no': 'نروژی',
  'da': 'دانمارکی',
  'is': 'ایسلندی',
  'af': 'آفریکانس',
  'id': 'اندونزیایی',
  'ms': 'مالایی',
  'uz': 'ازبکی',
  'el': 'یونانی',
  'pl': 'لهستانی',
  'cs': 'چکی',
  'sk': 'اسلواکی',
  'ro': 'رومانیایی',
  'sq': 'آلبانیایی',
};

String langLabel(String code) => langNames[code] ?? code;

const sharedOnly = ['silero_vad.onnx', 'tinypar.tpar', 'tinylid.bin'];
const modelBase = 'https://raw.githubusercontent.com/saleh-movahedi/android-dictation/models';
