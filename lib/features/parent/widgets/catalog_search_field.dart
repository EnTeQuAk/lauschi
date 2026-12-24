import 'package:flutter/material.dart';
import 'package:lauschi/core/theme/app_theme.dart';

/// How long the search waits for you to stop typing.
const searchDebounce = Duration(milliseconds: 400);

/// The search field on top of the tabs in "Inhalte entdecken". The X that
/// clears it shows as soon as there's text.
class CatalogSearchField extends StatelessWidget {
  const CatalogSearchField({
    required this.controller,
    required this.hintText,
    required this.onChanged,
    super.key,
  });

  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.screenH,
        vertical: AppSpacing.sm,
      ),
      child: ListenableBuilder(
        listenable: controller,
        builder:
            (context, _) => TextField(
              controller: controller,
              onChanged: onChanged,
              decoration: InputDecoration(
                hintText: hintText,
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon:
                    controller.text.trim().isNotEmpty
                        ? IconButton(
                          onPressed: () {
                            controller.clear();
                            FocusScope.of(context).unfocus();
                            onChanged('');
                          },
                          icon: const Icon(Icons.close_rounded),
                        )
                        : null,
              ),
            ),
      ),
    );
  }
}
