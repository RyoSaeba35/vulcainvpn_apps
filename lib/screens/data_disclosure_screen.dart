import 'dart:io';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import '../colors.dart';
import '../widgets/auth_ui.dart';
import '../l10n/auth_strings.dart';

/// Data disclosure required by App Review guideline 5.4 (VPN apps):
/// "a clear declaration of what user data will be collected and how it will
/// be used on an app screen prior to any user action to purchase or
/// otherwise use the service".
///
/// Shown once, before sign in / sign up, on iOS. (macOS still sells on the
/// website, so the "payments handled by Apple" sentence would not be true
/// there: extend [isRequired] when the Mac app moves to in-app purchase.) The texts must
/// stay in line with https://www.vulcainvpn.com/privacy.
class DataDisclosureScreen extends StatelessWidget {
  final VoidCallback onAccepted;

  const DataDisclosureScreen({super.key, required this.onAccepted});

  /// Bump when the disclosure text changes materially, to show it again.
  static const int _version = 1;
  static const String _prefKey = 'data_disclosure_accepted_version';

  static bool get isRequired => Platform.isIOS;

  static Future<bool> needsToBeShown() async {
    if (!isRequired) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getInt(_prefKey) ?? 0) < _version;
    } catch (_) {
      return true; // When in doubt, show it
    }
  }

  static Future<void> _saveAccepted() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefKey, _version);
    } catch (_) {}
  }

  Future<void> _openPolicy() async {
    final uri = Uri.parse('https://www.vulcainvpn.com/privacy');
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final s = AuthStrings.of(context);
    return Scaffold(
      backgroundColor: MyColors.myBrown,
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(28, 24, 28, 8),
                children: [
                  const Icon(Icons.privacy_tip_outlined, size: 56, color: MyColors.myOrange),
                  const SizedBox(height: 16),
                  AuthUi.title(s.disclosureTitle, subtitle: s.disclosureIntro),
                  const SizedBox(height: 20),
                  _section(s.disclosureCollectTitle),
                  _bullet(s.disclosureAccount),
                  _bullet(s.disclosureConnectionLogs),
                  _bullet(s.disclosureActivity),
                  _bullet(s.disclosureCountry),
                  _section(s.disclosureNeverTitle),
                  _bullet(s.disclosureNever, icon: Icons.block),
                  _section(s.disclosureUseTitle),
                  _paragraph(s.disclosureUse),
                  _section(s.disclosureShareTitle),
                  _paragraph(s.disclosureShare),
                  const SizedBox(height: 8),
                  Center(
                    child: TextButton(
                      onPressed: _openPolicy,
                      child: Text(
                        s.disclosureReadPolicy,
                        style: const TextStyle(color: Colors.white70, fontSize: 13, decoration: TextDecoration.underline),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 8, 28, 16),
              child: AuthButton(
                label: s.disclosureAccept,
                onPressed: () async {
                  await _saveAccepted();
                  onAccepted();
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _section(String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 8),
      child: Text(
        text,
        style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
      ),
    );
  }

  Widget _bullet(String text, {IconData icon = Icons.circle}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Icon(icon, size: icon == Icons.circle ? 7 : 15, color: MyColors.myOrange),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(text, style: const TextStyle(color: Colors.white70, fontSize: 14, height: 1.4)),
          ),
        ],
      ),
    );
  }

  Widget _paragraph(String text) {
    return Text(text, style: const TextStyle(color: Colors.white70, fontSize: 14, height: 1.4));
  }
}
