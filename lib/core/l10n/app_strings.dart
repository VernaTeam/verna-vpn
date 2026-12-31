import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../features/diagnostics/data/app_log.dart';
import '../geo/country_names.dart';

enum AppLang { fa, en }

class S {
  final AppLang lang;
  const S(this.lang);

  bool get isFa => lang == AppLang.fa;
  String _t(String fa, String en) => isFa ? fa : en;

  String get appName => _t('ورنا وی‌پی‌ان', 'Verna VPN');
  String get appTagline =>
      _t('کانفیگ‌های رایگان و تست‌شده', 'Free, tested configs');

  String get tabAll => _t('همه', 'All');
  String get tabText => _t('متنی', 'URI');
  String get tabFile => _t('فایلی', 'File');

  String get copy => _t('کپی', 'Copy');
  String get connect => _t('اتصال', 'Connect');

  // -- tunnel screen ---------------------------------------------------
  String get statusConnected => _t('متصل', 'Connected');
  String get statusDisconnected => _t('قطع', 'Not connected');
  String get statusPreparing => _t('در حال آماده‌سازی', 'Getting ready');
  String get statusSearching =>
      _t('در حال یافتن سرور سالم', 'Finding a working server');
  String get statusFailed => _t('اتصال برقرار نشد', 'Could not connect');

  String get autoSelect => _t('انتخاب خودکار', 'Automatic');
  String get bestAvailable =>
      _t('بهترین سرور در دسترس', 'Best available server');

  String get statDownload => _t('دانلود', 'Download');
  String get statUpload => _t('آپلود', 'Upload');
  String get statPing => _t('پینگ', 'Ping');
  String get tabHome => _t('خانه', 'Home');
  String get tabServers => _t('سرورها', 'Servers');
  String get tabStats => _t('آمار', 'Stats');
  String get tabConnect => _t('اتصال', 'Connect');
  String get tabUsage => _t('مصرف', 'Usage');
  String get tabPlan => _t('اشتراک', 'Plan');

  String get usage => _t('مصرف', 'Usage');
  String get lastFourteenDays => _t('۱۴ روز گذشته', 'Last 14 days');
  String get thisSession => _t('این جلسه', 'This session');
  String get today => _t('امروز', 'today');
  String get comparedToBusiestDay =>
      _t('نسبت به پرمصرف‌ترین روز', 'compared with the busiest day');
  String get usageEmpty =>
      _t('هنوز چیزی از تونل عبور نکرده', 'Nothing has gone through the tunnel yet');
  String get sessionDuration => _t('مدت اتصال', 'Session');
  String get upload => _t('آپلود', 'Upload');
  String get duration => _t('مدت', 'Duration');

  // User subscriptions.
  String get subMine => _t('ساب‌های من', 'My subscriptions');
  String get subMineHint =>
      _t('لینک ساب خودتان را اضافه کنید', 'Add your own subscription links');
  String get subAdded => _t('ساب اضافه شده', 'added');
  String get subAdd => _t('افزودن ساب', 'Add subscription');
  String get subName => _t('نام (اختیاری)', 'Name (optional)');
  String get subUrl => _t('لینک ساب', 'Subscription link');
  String get subPaste => _t('چسباندن', 'Paste');
  String get subCancel => _t('انصراف', 'Cancel');
  String get subDelete => _t('حذف', 'Delete');
  String get subDeleteQ => _t('این ساب و سرورهایش حذف شود؟',
      'Remove this subscription and its servers?');
  String get subRefreshAll => _t('به‌روزرسانی همه', 'Refresh all');
  String get subServers => _t('سرور', 'servers');
  String get subUpdated => _t('به‌روزرسانی', 'updated');
  String get subNever => _t('هنوز دریافت نشده', 'not fetched yet');
  String get subUnsupported => _t('پشتیبانی‌نشده', 'unsupported');
  String get subEmptyTitle =>
      _t('هنوز سابی اضافه نکرده‌اید', 'No subscriptions yet');
  String get subEmptyBody => _t(
        'اگر لینک ساب شخصی دارید، اینجا اضافه کنید. سرورهایش روی همین گوشی '
            'تست می‌شوند و در اتصال خودکار اول امتحان می‌شوند.',
        'If you have a subscription link of your own, add it here. Its '
            'servers are tested on this phone and tried first when '
            'connecting automatically.',
      );
  String get subPrivacy => _t(
        'ساب‌های شما فقط روی همین گوشی می‌مانند و هیچ‌وقت به سرور ورنا '
            'فرستاده نمی‌شوند.',
        "Your subscriptions stay on this phone. They are never sent to "
            "Verna's server.",
      );
  String get subSectionMine => _t('از ساب‌های شما', 'From your subscriptions');
  String get subSectionVerna => _t('سرورهای ورنا', 'Verna servers');
  String get subManage => _t('مدیریت', 'Manage');
  String get subErrInvalidUrl => _t(
      'لینک معتبر نیست؛ باید با http یا https شروع شود.',
      'Not a valid link. It must start with http:// or https://');
  String get subErrDuplicate =>
      _t('این لینک قبلاً اضافه شده.', 'This link is already added.');
  String get subErrUnreachable => _t(
      'به لینک نرسیدیم. اگر روی گیت‌هاب است، بعد از وصل شدن دوباره امتحان کنید.',
      "Couldn't reach the link. If it's on GitHub, try again while connected.");
  String get subErrStatus =>
      _t('سرور ساب خطا برگرداند.', 'The subscription server returned an error.');
  String get subErrEmpty =>
      _t('در این لینک کانفیگی پیدا نشد.', 'No configs found at this link.');
  String get subErrUnsupported => _t(
      'کانفیگ‌های این لینک با این اپ اجرا نمی‌شوند.',
      "None of this link's configs can run in this app.");
  String get subJustNow => _t('همین حالا', 'just now');
  String get subMinAgo => _t('دقیقه پیش', 'min ago');
  String get subHourAgo => _t('ساعت پیش', 'h ago');
  String get subDayAgo => _t('روز پیش', 'd ago');
  String get subTitle => _t('ساب‌ها', 'Subscriptions');
  String get subSectionBuiltIn => _t('ساب‌های ورنا', 'Verna subscriptions');
  String get subBuiltInHint => _t(
        'به‌طور پیش‌فرض روشن‌اند و سرورهایشان هر روز روی سرور ورنا تست '
            'می‌شوند. هر کدام را نخواستید خاموش کنید.',
        "On by default. Their servers are tested on Verna's server every "
            "day; switch off any you don't want.",
      );
  String get subPoolName => _t('سرورهای اصلی ورنا', 'Verna main servers');
  String get subPoolHint =>
      _t('هر روز روی سرور ورنا تست می‌شوند', "Tested on Verna's server every day");
  String get subKeepOne =>
      _t('حداقل یک ساب باید روشن بماند', 'Keep at least one subscription on');
  String get subKindMixed => _t('ترکیبی', 'Mixed');
  String get subHealthy => _t('سالم', 'healthy');
  String get subOf => _t('از', 'of');
  String get subWorkHere => _t('روی این گوشی', 'work here');
  String get subBuiltInLoading =>
      _t('در حال دریافت ساب‌های ورنا…', 'Loading Verna subscriptions…');
  String get subBuiltInFailed => _t(
      'به سرور ورنا نرسیدیم؛ کمی بعد دوباره امتحان کنید.',
      "Couldn't reach Verna's server. Try again in a moment.");
  String get subDefaultName => _t('ساب', 'Subscription');
  String get subStripVerna => _t('ساب ورنا', 'Verna subscriptions');
  String get subStripMine => _t('ساب شما', 'yours');
  String get shareResults =>
      _t('ارسال ناشناس نتیجه‌ی تست‌ها', 'Share test results anonymously');
  // Rewritten on 2026-10-01, when sessions joined server results. A switch
  // whose description is out of date is worse than no description: the user
  // agreed to something narrower than what now happens.
  String get shareResultsHint => _t(
        'اینکه کدام سرورها روی این گوشی کار کردند، هر اتصال چقدر طول کشید و '
            'چقدر مصرف داشت، و اتصال‌های ناموفق با دلیلشان — بدون IP، بدون '
            'موقعیت دقیق، و بدون هیچ ردی از اینکه داخل تونل چه کردید. '
            'ساب‌های خودتان هرگز فرستاده نمی‌شوند.',
        'Which servers worked on this phone, how long each connection lasted '
            'and how much it moved, and failed attempts with their reason — no '
            'IP, no precise location, and nothing about what you did inside the '
            'tunnel. Your own subscriptions are never sent.',
      );

  String get anonId =>
      _t('شناسه ناشناس این نصب', 'Anonymous id for this install');
  String get anonIdHint => _t(
        'یک عدد تصادفی که فقط برای کنار هم گذاشتن گزارش‌های همین نصب به کار '
            'می‌رود. از مشخصات گوشی ساخته نشده. با صفر کردن آن، گزارش‌های قبلی '
            'دیگر به گزارش‌های بعدی وصل نمی‌شوند.',
        'A random number, used only to group the reports from this install. '
            'Not '
            'derived from anything about the phone. Resetting it makes earlier '
            'reports unlinkable from later ones.',
      );
  String get resetAnonId => _t('صفر کردن', 'Reset');
  String get anonIdReset => _t('شناسه جدید ساخته شد', 'A new id was made');

  String get statData => _t('داده', 'Data');
  String get securelyConnected =>
      _t('اتصال شما امن است', 'You are securely connected');
  String get disconnect => _t('قطع اتصال', 'Disconnect');
  String get protected => _t('محافظت‌شده', 'Protected');
  String get exitAddress => _t('آدرس خروجی', 'Exit address');
  String get statsWhenConnected => _t(
        'وقتی متصل شدی، آمار اینجا می‌آید',
        'Statistics appear once you are connected',
      );
  String get openInTelegram => _t('اتصال در تلگرام', 'Open in Telegram');
  String get telegramProxy => _t('پروکسی تلگرام', 'Telegram proxy');
  String get telegramOnly => _t(
        'فقط تلگرام را تونل می‌کند، نه کل گوشی را',
        'Tunnels Telegram only, not the whole device',
      );
  String get ping => _t('پینگ', 'Ping');
  String get notTested => _t('تست نشده', 'Not tested');

  // Wording from the design handoff, kept as it was written there rather than
  // paraphrased: the Persian was authored alongside the English and reads as
  // one voice.
  String get change => _t('تغییر', 'Change');
  String get autoMeta => _t('خودکار · بر اساس پینگ', 'AUTO · by measured ping');
  String get hintOff => _t('اتصال امن ورنا', 'Secure Verna tunnel');
  String get hintBusy => _t('در حال یافتن سرور…', 'Finding a server…');
  String get hintOn => _t('برای قطع لمس کن', 'Tap to disconnect');
  String get failHint => _t('برای تلاش دوباره لمس کن', 'Tap to try again');
  String get failTitle =>
      _t('سرور در دسترس نبود', 'Could not reach a server');
  String get otherServer => _t('سرور دیگر', 'Other server');
  String get permissionDenied =>
      _t('اجازهٔ VPN داده نشد', 'VPN permission denied');

  /// What to do about it. A declined dialog is fixed by not declining it --
  /// the old screen said only "permission denied" and a code, and five
  /// people hit it 38 times over eight days of 1.0.8.
  String get permissionDeniedHelp => _t(
      'اندروید یک بار اجازه می‌خواهد. دوباره «اتصال» را بزنید و در پنجره‌ای که باز می‌شود «تأیید» را انتخاب کنید.',
      'Android asks once. Tap Connect again and choose OK in the window that opens.');

  /// Android refused without asking. The fix is outside this app, so the
  /// message has to name where.
  String get permissionBlocked => _t(
      'اندروید بدون پرسیدن اجازه نداد',
      'Android blocked the VPN without asking');

  String get permissionBlockedHelp => _t(
      'احتمالاً یک فیلترشکن دیگر روی «همیشه روشن» تنظیم شده. در تنظیمات گوشی › شبکه › VPN آن را خاموش کنید.',
      'Another VPN app is probably set to Always-on. Turn it off in Settings › Network › VPN.');
  String get fetchFailed =>
      _t('لیست سرورها دریافت نشد', 'Could not fetch the server list');
  String get noInternet => _t('اینترنت وصل نیست', 'No internet connection');
  String get noCandidates =>
      _t('سرور قابل استفاده‌ای نبود', 'No usable servers');
  String get moreActions => _t('گزینه‌های بیشتر', 'More');
  String get details => _t('جزئیات', 'Details');
  String get unknownCountry => _t('نامشخص', 'Unknown');
  String get testedHere => _t('تست‌شده روی این گوشی', 'Tested on this device');
  String get testingNow => _t('در حال تست', 'Testing');
  String get workingServers => _t('سرور سالم', 'working');
  String get blocked => _t('مسدود', 'Blocked');
  String get noTraffic => _t('بدون عبور', 'No traffic');
  String get testServers => _t('تست سرورها', 'Test servers');
  String testingProgress(int done, int total) =>
      _t('تست $done از $total…', 'Testing $done of $total…');
  String testedResult(int working, int total) => _t(
        '$working از $total سرور از اینجا کار می‌کند',
        '$working of $total work from here',
      );
  String get testWhileConnected => _t(
        'برای تست، اول قطع کن',
        'Disconnect first to test servers',
      );
  String get lastVerified => _t('آخرین تأیید', 'Last verified');
  String get justNow => _t('همین الان', 'just now');
  String minutesAgo(int m) => _t('$m دقیقه پیش', '$m min ago');
  String hoursAgo(int h) => _t('$h ساعت پیش', '$h h ago');

  String get configList => _t('فهرست کانفیگ‌ها', 'Config list');
  String get chooseLocation => _t('انتخاب کشور', 'Choose location');
  String get diagnostics => _t('عیب‌یابی', 'Diagnostics');
  String get diagApp => _t('اپلیکیشن', 'App');
  String get diagDevice => _t('دستگاه', 'Device');
  String get diagNetwork => _t('شبکه', 'Network');
  String get diagServer => _t('سرور', 'Server');
  String get diagEvents => _t('رویدادها', 'Events');
  String get diagNoEvents =>
      _t('هنوز رویدادی ثبت نشده', 'Nothing logged yet');
  String get diagEarlier =>
      _t('اجراهای پیشین', 'Earlier runs');
  String diagEarlierLines(int n) =>
      _t('${_n('$n')} خط ذخیره‌شده', '$n lines on file');
  String get clear => _t('پاک‌کردن', 'Clear');
  String get unreachable => _t('در دسترس نیست', 'unreachable');
  String selectedCount(int n) => _t('$n انتخاب‌شده', '$n selected');
  String get checkingServers =>
      _t('در حال بررسی سرورها…', 'Checking servers…');
  String get searchCountry => _t('جستجوی کشور', 'Search country');
  String get refresh => _t('به‌روزرسانی', 'Refresh');
  String get retry => _t('تلاش دوباره', 'Try again');

  String get testBlockedWhileConnected =>
      _t('برای تست، اول قطع کنید', 'Disconnect first to test');

  /// Said when the asked-for country had nothing that worked and the
  /// connection came up somewhere else. Naming both countries, because the
  /// quiet version of this is an app that ignores what you asked for.
  String countryUnavailable(String asked, String used) => _t(
      'هیچ سروری در $asked جواب نداد. اتصال از $used برقرار شد.',
      'No server in $asked answered. Connected through $used instead.');

  /// Shown when a connect fails hard on the heels of another one.
  ///
  /// Not a scold and not a spinner the user cannot skip: the button still
  /// works. It is the one true thing the app can say at that moment, from its
  /// own measurements -- trying again right now is worth about an eighth of
  /// what trying again in a couple of minutes is worth, because what failed
  /// was the minute rather than the server.
  String get blockedRightNow => _t(
      'شبکه همین حالا سخت‌گیری می‌کند. یکی دو دقیقه صبر کنید؛ خیلی بیشتر از تلاش دوباره جواب می‌دهد.',
      'The network is blocking heavily right now. Waiting a minute or two '
          'works far better than trying again.');
  String get noSearchResults =>
      _t('کشوری پیدا نشد', 'No country matches that');
  String get noVerifiedCountries => _t(
        'فعلاً هیچ کشوری سرور تأییدشده ندارد',
        'No country has a verified server right now',
      );
  String serversAvailable(int count) => _t(
        '${_n(count)} سرور تأییدشده',
        '$count verified servers',
      );
  String get settings => _t('تنظیمات', 'Settings');

  String get msgFetchingList =>
      _t('در حال گرفتن فهرست سرورها…', 'Fetching server list…');
  String get msgFetchFailed =>
      _t('خطا در گرفتن فهرست سرورها', 'Could not fetch the server list');
  String get msgQuickCheck =>
      _t('بررسی سریع سرورها…', 'Quick-checking servers…');
  String get msgPermissionDenied =>
      _t('اجازهٔ VPN داده نشد', 'VPN permission was denied');
  String get msgNoConfigs =>
      _t('کانفیگی برای اتصال پیدا نشد', 'No usable server was found');
  String get msgUnstable => _t('اتصال ناپایدار بود، دوباره تلاش کن',
      'The connection was unstable -- try again');
  String get msgStopped => _t('قطع شد', 'Disconnected');

  String testingBatch(int count) => _t(
        'آزمایش $count سرور به‌صورت هم‌زمان…',
        'Testing $count servers at once…',
      );
  String get serverDidNotRespond => _t(
        'این سرور جواب نداد',
        "That server didn't respond",
      );
  String noneAnswered(int count) => _t(
        'هیچ‌کدام از $count سرور جواب نداد',
        'None of the $count servers responded',
      );
  String serverProgress(int done, int total) => _t(
        'سرور $done از $total',
        'Server $done of $total',
      );
  String connectError(Object error) =>
      _t('خطا در اتصال: $error', 'Connection error: $error');
  String get pressConnect => _t(
        'دکمهٔ اتصال را بزن',
        'Press Connect',
      );
  String get download => _t('دانلود', 'Download');
  String get filter => _t('فیلتر', 'Filter');
  String get clearFilter => _t('پاک‌کردن فیلتر', 'Clear filter');
  String get search => _t('جستجو...', 'Search...');
  String get about => _t('درباره', 'About');
  String get showQr => _t('نمایش QR', 'Show QR');
  String get qrTitle => _t('اسکن با اپ VPN', 'Scan with VPN app');
  String get qrHintText =>
      _t('این QR را با v2rayNG یا Hiddify اسکن کنید',
         'Scan this QR with v2rayNG or Hiddify');
  String get qrHintFile =>
      _t('اسکن کنید تا فایل دانلود شود', 'Scan to download the file');

  String get copied => _t('کپی شد ✓', 'Copied ✓');
  String get noConfigs => _t('کانفیگی یافت نشد', 'No configs found');
  String get error => _t('خطا در دریافت داده', 'Failed to load data');
  String get noApp => _t('اپ مناسب نصب نیست', 'No compatible app installed');
  String get downloading => _t('در حال دانلود...', 'Downloading...');
  String get downloaded => _t('دانلود شد', 'Downloaded');
  String get downloadFailed => _t('دانلود ناموفق', 'Download failed');

  String get filterByType => _t('فیلتر بر اساس پروتکل', 'Filter by protocol');
  String get filterByCountry => _t('فیلتر بر اساس کشور', 'Filter by country');
  String get allTypes => _t('همه پروتکل‌ها', 'All protocols');
  String get allCountries => _t('همه کشورها', 'All countries');

  String get protocol => _t('پروتکل', 'Protocol');

  // ── Aurora: the connect screen, the map, and the locations list ──────────
  //
  // The design's own wording where the app can honestly say the same thing.
  // Where it cannot -- a quota, an ad blocker, a device list -- there is no
  // string here, because the card was not built.
  String get selectedLocation =>
      _t('لوکیشن انتخاب‌شده', 'Selected location');
  String get fastestServer => _t('سریع‌ترین سرور', 'Fastest server');
  String get fastestServerSub =>
      _t('بر اساس تستی که خود گوشی گرفته', 'Chosen by this phone\'s own test');
  String get allLocations => _t('همه لوکیشن‌ها', 'All locations');
  String get statusProtected => _t('محافظت روشن', 'Protected');
  String get statusNotProtected => _t('محافظت خاموش', 'Not protected');
  String get statusDisconnecting => _t('در حال قطع', 'Disconnecting');
  // Latin in both languages, with the colon the owner asked for on 2026-09-30:
  // these label an address, and an address is read left to right whatever the
  // rest of the screen is doing.
  String get vpnIpLabel => 'VPN IP :';
  String get ownIpLabel => 'Your IP :';
  String get timeProtected => _t('زمان محافظت', 'Time protected');
  String get thisWeek => _t('این هفته', 'this week');
  String get liveSpeed => _t('سرعت لحظه‌ای', 'Live speed');
  String get healthyServers => _t('سرور سالم', 'Healthy servers');
  String get pingExcellent => _t('عالی', 'Excellent');
  String get pingGood => _t('خوب', 'Good');
  String get pingSlow => _t('کند', 'Slow');
  String get pingUnknown => _t('اندازه‌گیری نشده', 'Not measured');
  String get tabLocations => _t('لوکیشن‌ها', 'Locations');
  /// Short on purpose: it is a nav label under an icon, five to a row, and
  /// "Subscriptions" arrived on the phone as "Subscriptio…".
  String get tabSubscriptions => _t('ساب‌ها', 'Subs');
  String get mapOffline =>
      _t('نقشه در دسترس نیست', 'Map unavailable');

  /// A country's name in the language being read.
  ///
  /// Not `country`: that name was already taken by the "Country" label on the
  /// filter sheet, and Dart will not let a class hold both.
  String countryName(String code) =>
      lang == AppLang.fa ? CountryNames.persian(code) : CountryNames.of(code);

  /// Digits as the language writes them.
  ///
  /// Persian digits in prose, because that is what a Persian sentence reads
  /// like. Telemetry -- pings, addresses, throughput, the session timer --
  /// stays Latin and monospaced: those are numbers to compare and copy, not
  /// words, and they are already isolated LTR wherever they appear.
  String _n(Object value) {
    final text = '$value';
    if (lang != AppLang.fa) return text;
    const persian = ['۰', '۱', '۲', '۳', '۴', '۵', '۶', '۷', '۸', '۹'];
    return text.replaceAllMapped(
      RegExp(r'[0-9]'),
      (match) => persian[int.parse(match[0]!)],
    );
  }

  /// How many servers this phone found working in one country.
  String healthyHere(int count) => _t(
        '${_n(count)} سرور سالم',
        '$count working here',
      );

  /// The row that opens the full config list for one country.
  String allServersIn(String country) => _t(
        'همه سرورهای $country',
        'All servers in $country',
      );

  String get allServers =>
      _t('همه سرورها، با فیلتر و جست‌وجو', 'All servers, with filters');
  String get untestedYet => _t('هنوز تست نشده', 'Not tested yet');
  String get testingHere => _t('در حال تست روی گوشی…', 'Testing on this phone…');
  String get country => _t('کشور', 'Country');
  String get quality => _t('کیفیت', 'Quality');
  String get recommendedApp => _t('اپ پیشنهادی', 'Recommended app');
  String get configContent => _t('محتوای کانفیگ', 'Config content');
  String get fileType => _t('نوع فایل', 'File type');

  // Quality labels
  String get qHigh => _t('عالی', 'High');
  String get qMedium => _t('متوسط', 'Medium');
  String get qLow => _t('ضعیف', 'Low');
  String get qUnknown => _t('نامشخص', 'Unknown');

  String get language => _t('زبان', 'Language');
  String get persian => _t('فارسی', 'Persian');
  String get english => _t('انگلیسی', 'English');
  String get theme => _t('تم', 'Theme');
  String get themeLight => _t('روشن', 'Light');
  String get themeDark => _t('تاریک', 'Dark');
  String get themeSystem => _t('سیستم', 'System');
  String get clearCache => _t('پاک کردن کش', 'Clear cache');
  String get cacheCleared => _t('کش پاک شد', 'Cache cleared');
  String get telegramChannel => _t('کانال تلگرام', 'Telegram channel');
  String get channelPromo =>
      _t('کانفیگ‌های تازه هر روز تو کانال ما', 'Fresh configs every day in our channel');
  String get channelJoin => _t('عضویت', 'Join');
  String get channelMoreConfigs =>
      _t('تو کانال کانفیگ‌های دیگه هم هست', 'More configs in our channel');
  String get appearance => _t('ظاهر', 'Appearance');
  String get connection => _t('اتصال', 'Connection');
  String get maintenance => _t('درباره و نگهداری', 'About & maintenance');

  // -- updates ---------------------------------------------------------
  String get checkForUpdates => _t('بررسی نسخه جدید', 'Check for updates');
  String get checkForUpdatesHint =>
      _t('آخرین نسخه را از گیت‌هاب بررسی می‌کند',
          'Looks for a newer release on GitHub');
  String get checkingForUpdates => _t('در حال بررسی…', 'Checking…');
  String get upToDate =>
      _t('نسخه شما به‌روز است', 'You are on the latest version');
  String get updateCheckFailed =>
      _t('بررسی ممکن نشد', 'Could not check for updates');
  String updateAvailable(String version) =>
      _t('نسخه $version منتشر شده', 'Version $version is available');
  // One line, in both languages. The dialog used to explain the whole
  // mechanism -- which file, which browser, whose job the install is -- and
  // the owner cut it on 2026-09-30: the buttons already say what happens.
  String updateBody(String version) =>
      'Verna VPN $version is available on GitHub.';
  String get whatsNew => _t('چه چیزی تازه است', "What's new");

  /// What a release that named nothing worth naming gets. Every app on the
  /// phone says a version of this, because it is usually the truth.
  String get genericChanges =>
      _t('رفع اشکال و بهبود عملکرد', 'Bug fixes and performance improvements');

  String get updateNow => _t('دریافت', 'Get it');
  String get notNow => _t('بعداً', 'Not now');
  String get openedInBrowser =>
      _t('لینک در مرورگر باز شد', 'Opened in your browser');
  String get couldNotOpenBrowser =>
      _t('مرورگر باز نشد', 'Could not open a browser');
  String get autoConnect => _t('اتصال خودکار', 'Auto-connect');
  String get autoConnectHint =>
      _t('با باز شدن برنامه وصل شو', 'Connect as soon as the app opens');
  String get killSwitch => _t('قطع اضطراری', 'Kill switch');
  String get killSwitchHint => _t(
      'اگر تونل قطع شد، اینترنت را ببند',
      'Block traffic if the tunnel drops');
  String get splitTunneling => _t('تونل انتخابی', 'Split tunneling');
  String get splitTunnelingHint =>
      _t('برنامه‌هایی که بدون فیلترشکن وصل شوند',
         'Apps that skip the VPN');

  /// The row's summary once something is chosen.
  String splitCount(int n) => n == 0
      ? splitTunnelingHint
      : _t('$n برنامه بدون فیلترشکن',
          n == 1 ? '1 app skips the VPN' : '$n apps skip the VPN');

  String get splitIntro => _t(
      'برنامه‌هایی که تیک بزنید مستقیم به اینترنت وصل می‌شوند و از فیلترشکن رد نمی‌شوند؛ مثلاً اپ بانک یا برنامه‌هایی که با IP خارج کار نمی‌کنند.',
      'Ticked apps go straight to the internet instead of through the VPN: a banking app, for example, or any app that refuses a foreign address.');
  String get appliesNextConnect => _t(
      'تغییرات از اتصال بعدی اعمال می‌شود.',
      'Changes take effect the next time you connect.');
  String get searchApps => _t('جستجوی برنامه', 'Search apps');
  String get noAppsFound => _t('برنامه‌ای پیدا نشد', 'No apps found');
  String get lanAccess => _t('دسترسی به شبکه محلی', 'Local network access');
  String get lanAccessHint => _t(
      'دستگاه‌های شبکه خانگی بدون تونل',
      'Reach devices on your own network directly');
  String get notBuiltYet => _t('به‌زودی', 'Soon');
  String get dnsLabel => _t('DNS', 'DNS');
  String get dnsHint =>
      _t('از طریق تونل، رمزگذاری‌شده', 'Encrypted, through the tunnel');
  String get selectionLabel => _t('انتخاب سرور', 'Server selection');
  String get selectionHint => _t(
      'سریع‌ترین سرور بر اساس تست همین دستگاه',
      'Fastest server, by the test run on this device');
  String get resetUsage => _t('پاک کردن آمار مصرف', 'Clear usage history');
  String get resetUsageHint =>
      _t('نمودار ۱۴ روزه از این دستگاه', 'The 14-day chart on this device');
  String get version => _t('نسخه', 'Version');

  String get plan => _t('اشتراک', 'Subscription');
  String get planFree => _t('رایگان', 'Free');
  String get planSoon => _t('به‌زودی فعال می‌شود', 'Coming soon');
  String get planHeadline =>
      _t('اشتراک ویژه', 'Verna Premium');
  String get planCurrent => _t('اشتراک فعلی · رایگان', 'Current plan · Free');
  String get planActive => _t('فعال', 'Active');
  String get planData => _t('حجم', 'Data');
  String get planDays => _t('اعتبار', 'Validity');
  String get planPrice => _t('هزینه', 'Cost');
  String get planBody => _t(
        'در حال حاضر همه‌ی امکانات برنامه رایگان و بدون محدودیت است. '
        'اشتراک ویژه بعداً اینجا اضافه می‌شود.',
        'Everything in the app is free and unlimited right now. '
        'A premium plan will appear here later.',
      );

  String get configsLabel => _t('کانفیگ', 'configs');
  String get textLabel => _t('متنی', 'text');
  String get fileLabel => _t('فایلی', 'file');
  String daysAgo(int d) => _t('$d روز پیش', '${d}d ago');
}

const _kLangKey = 'app_lang';

class LangNotifier extends AsyncNotifier<AppLang> {
  @override
  Future<AppLang> build() async {
    final prefs = await SharedPreferences.getInstance();
    // English unless the user has chosen otherwise. The app ships publicly,
    // so Persian is a preference rather than the default.
    return prefs.getString(_kLangKey) == 'fa' ? AppLang.fa : AppLang.en;
  }

  Future<void> setLang(AppLang lang) async {
    AppLog.instance.info('Setting changed', detail: 'language ${lang.name}');
    state = AsyncData(lang);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLangKey, lang == AppLang.en ? 'en' : 'fa');
  }
}

final langProvider =
    AsyncNotifierProvider<LangNotifier, AppLang>(LangNotifier.new);

final stringsProvider = Provider<S>((ref) {
  final lang = ref.watch(langProvider).valueOrNull ?? AppLang.en;
  return S(lang);
});
