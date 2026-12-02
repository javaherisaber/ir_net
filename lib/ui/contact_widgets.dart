import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ir_net/utils/app_info.dart';
import 'package:ir_net/utils/update_checker.dart';
import 'package:url_launcher/url_launcher.dart';

import 'components.dart';
import 'connection_widgets.dart' show copyToClipboard;
import 'theme.dart';

/// A way to reach the developer, or the source code.
class ContactLink {
  const ContactLink({
    required this.label,
    required this.display,
    required this.copyText,
    required this.icon,
    required this.uri,
    this.copyTooltip = 'Copy link',
  });

  final String label;

  /// What the row shows ("@handle", "owner/repo").
  final String display;

  /// What Copy puts on the clipboard: the address or the full link.
  final String copyText;
  final IconData icon;
  final Uri uri;
  final String copyTooltip;
}

class ContactLinks {
  ContactLinks._();

  static const emailAddress = 'm.javaherisaber@gmail.com';
  static const telegramUrl = 'https://t.me/mehdi_javaherisaber';
  static const sourceUrl = 'https://github.com/${UpdateChecker.defaultRepo}';

  /// The subject names the version, so a report says which build it's about.
  static ContactLink get email => ContactLink(
        label: 'Email',
        display: emailAddress,
        copyText: emailAddress,
        copyTooltip: 'Copy address',
        icon: Icons.mail_outline,
        uri: Uri(
          scheme: 'mailto',
          path: emailAddress,
          // Encoded by hand: queryParameters would turn spaces into "+",
          // which some mail apps show as is.
          query: 'subject=${Uri.encodeComponent(AppInfo.version.isEmpty ? 'IRNet' : 'IRNet ${AppInfo.version}')}',
        ),
      );

  static final telegram = ContactLink(
    label: 'Telegram',
    display: '@mehdi_javaherisaber',
    copyText: telegramUrl,
    icon: Icons.send_outlined,
    uri: Uri.parse(telegramUrl),
  );

  static final github = ContactLink(
    label: 'GitHub',
    display: UpdateChecker.defaultRepo,
    copyText: sourceUrl,
    icon: Icons.code,
    uri: Uri.parse(sourceUrl),
  );
}

/// Hands [uri] to the system (mail app, browser, or the Telegram app for
/// t.me links). False when nothing took it.
Future<bool> openExternally(Uri uri) async {
  try {
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

/// Contact: email and Telegram for the developer, and the GitHub repository.
/// A row opens its link; its copy button is the fallback where no mail app
/// or browser is set up.
class ContactSection extends StatelessWidget {
  const ContactSection({super.key, this.compact = false});
  final bool compact;

  /// How a row opens its link (tests record it instead).
  @visibleForTesting
  static Future<bool> Function(Uri uri) opener = openExternally;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppCard(
          gradient: AppGradients.card,
          padding: EdgeInsets.all(compact ? 16 : 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BrandMark(size: 32, version: AppInfo.version),
              const SizedBox(height: 12),
              Text(
                'Questions, bug reports or ideas are welcome by email or on Telegram. '
                'IRNet is open source: read the code and follow releases on GitHub.',
                style: AppText.ui(12.5, FontWeight.w400, AppColors.text2, height: 1.45),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        _group('Contact the developer', [
          ContactLinkRow(link: ContactLinks.email, compact: compact),
          ContactLinkRow(link: ContactLinks.telegram, compact: compact),
        ]),
        const SizedBox(height: 18),
        _group('Source code', [
          ContactLinkRow(link: ContactLinks.github, compact: compact),
        ]),
      ],
    );
  }

  Widget _group(String title, List<Widget> rows) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Overline(title),
        const SizedBox(height: 10),
        AppCard(
          padding: EdgeInsets.zero,
          clip: true,
          child: Column(
            children: [
              for (var i = 0; i < rows.length; i++) ...[
                if (i > 0) Container(height: 1, color: AppColors.line),
                rows[i],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// One contact: tap to open it, or copy it.
class ContactLinkRow extends StatelessWidget {
  const ContactLinkRow({super.key, required this.link, this.compact = false});
  final ContactLink link;
  final bool compact;

  Future<void> _open(BuildContext context) async {
    if (await ContactSection.opener(link.uri)) return;
    // Nothing on this device handles it: hand over the address instead.
    await Clipboard.setData(ClipboardData(text: link.copyText));
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(
      content: Row(
        children: [
          const Icon(Icons.copy_rounded, size: 15, color: AppColors.warn),
          const SizedBox(width: 9),
          Flexible(
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: 'No app could open ${link.label}, so it was copied: '),
                TextSpan(text: link.copyText, style: AppText.mono(12.5, FontWeight.w600, AppColors.text)),
              ]),
              style: AppText.ui(12.5, FontWeight.w500, AppColors.text),
            ),
          ),
        ],
      ),
      duration: const Duration(seconds: 4),
      backgroundColor: AppColors.card2,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(11),
        side: const BorderSide(color: AppColors.line2),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => _open(context),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 14 : 18, vertical: 14),
          child: Row(
            children: [
              IconTile(icon: link.icon, size: 36, iconSize: 18, radius: 11),
              SizedBox(width: compact ? 12 : 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(link.label, style: AppText.ui(13.5, FontWeight.w600, AppColors.text)),
                    const SizedBox(height: 3),
                    // Shrinks rather than cutting an address short on narrow phones.
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(link.display, maxLines: 1,
                          style: AppText.mono(12, FontWeight.w500, AppColors.text2)),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              if (!compact) ...[
                const Icon(Icons.open_in_new, size: 15, color: AppColors.text3),
                const SizedBox(width: 12),
              ],
              Tooltip(
                message: link.copyTooltip,
                child: IconActionButton(
                  icon: Icons.copy_rounded,
                  onPressed: () => copyToClipboard(context, link.copyText),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Home's way to Contact on phones, which have no sidebar.
class ContactSummaryCard extends StatelessWidget {
  const ContactSummaryCard({super.key, this.onTap});
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      onTap: onTap,
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
      child: Row(
        children: [
          const IconTile(icon: Icons.contact_support_outlined, size: 36, iconSize: 18, radius: 11),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Contact & source code', style: AppText.ui(13.5, FontWeight.w600, AppColors.text)),
                const SizedBox(height: 2),
                Text('Email, Telegram and GitHub', style: AppText.ui(11.5, FontWeight.w400, AppColors.text3)),
              ],
            ),
          ),
          const Icon(Icons.chevron_right, size: 20, color: AppColors.text3),
        ],
      ),
    );
  }
}
