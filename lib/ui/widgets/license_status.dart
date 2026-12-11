/// ライセンスの期限・状態の見せ方（docs/15_license.md）。
///
/// アプリの中では価格や購入の案内を出さない（ストアの規約、docs/15 §6）。
/// 更新は「契約の 担当」に頼んでもらう。
library;

import '../../core/epoch.dart';
import '../../core/license.dart';
import '../format.dart';
import 'section.dart';

/// 期限が近いと本部・スタッフに知らせ始める日数。
const int kLicenseWarningDays = 60;

/// エポック秒を「2028年3月31日」に。
String licenseDate(int epochSeconds) =>
    formatFullDateJa(dateTimeFromEpoch(epochSeconds));

/// 状態を 1 行で（例「2028年3月31日まで 有効」）。
String licenseStateLine(LicenseCert cert, int now) {
  switch (cert.stateAt(now)) {
    case LicenseState.active:
      return '${licenseDate(cert.validUntil)}まで 有効';
    case LicenseState.grace:
      return '期限（${licenseDate(cert.validUntil)}）を 過ぎました。'
          '${licenseDate(cert.graceUntil)}までは 使えます';
    case LicenseState.expired:
      return '期限が 切れています（${licenseDate(cert.graceUntil)}で 終わり）';
  }
}

/// 本部・スタッフ向けの注意（期限が近い・猶予中・期限切れ）。なければ null。
InfoBox? licenseWarningBox(LicenseCert cert, int now) {
  switch (cert.stateAt(now)) {
    case LicenseState.expired:
      return const InfoBox(
        '本部・スタッフとしての 新しい お知らせは 出せません。'
        '出した お知らせの 書きなおし・取り消しと、受信・SOS・中継は 使えます。'
        '契約の 担当に 更新を 頼み、届いた ライセンスコードを 本部の 端末で 入れてください。',
        kind: InfoKind.danger,
        title: 'ライセンスの 期限が 切れています',
      );
    case LicenseState.grace:
      return InfoBox(
        '${licenseDate(cert.graceUntil)}を 過ぎると、本部・スタッフとしての '
        '新しい お知らせを 出せなく なります。契約の 担当に 更新を 頼んでください。',
        kind: InfoKind.caution,
        title: 'ライセンスの 期限が 過ぎました',
      );
    case LicenseState.active:
      if (cert.validUntil - now <= kLicenseWarningDays * 86400) {
        return InfoBox(
          '${licenseDate(cert.validUntil)}で 期限に なります。契約の 担当に 更新を 頼んでください。',
          kind: InfoKind.caution,
          title: 'ライセンスの 更新の 時期です',
        );
      }
      return null;
  }
}
