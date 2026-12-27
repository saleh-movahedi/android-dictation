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
  Pack('en-fa', 'انگلیسی و فارسی', ['en', 'fa'], 30.1),
  Pack('ar', 'عربی', ['ar'], 31.3),
  Pack('tr-az', 'ترکی و آذری', ['tr', 'az'], 31.3),
  Pack('fr-de', 'فرانسه و آلمانی', ['fr', 'de'], 32.3),
  Pack('en-es-it-pt', 'انگلیسی، اسپانیایی، ایتالیایی، پرتغالی',
      ['en', 'es', 'it', 'pt'], 32.2),
  Pack('en-ru-uk', 'انگلیسی، روسی، اوکراینی', ['en', 'ru', 'uk'], 33.4),
  Pack('zh', 'چینی', ['zh'], 37.2),
  Pack('ja', 'ژاپنی', ['ja'], 38.8),
  Pack('ko', 'کره‌ای', ['ko'], 37.8),
  Pack('he', 'عبری', ['he'], 37.8),
  Pack('hi-mr-ur', 'هندی، مراتی، اردو', ['hi', 'mr', 'ur'], 31.8),
  Pack('nl-sv-no-da-is-af', 'هلندی و اسکاندیناوی',
      ['nl', 'sv', 'no', 'da', 'is', 'af'], 38.3),
  Pack('id-ms', 'اندونزیایی و مالایی', ['id', 'ms'], 31.3),
  Pack('uz', 'ازبکی', ['uz'], 34.2),
  Pack('el', 'یونانی', ['el'], 35.8),
  Pack('pl-cs-sk', 'لهستانی، چکی، اسلواکی', ['pl', 'cs', 'sk'], 31.8),
  Pack('ro-sq', 'رومانیایی و آلبانیایی', ['ro', 'sq'], 36.8),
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
