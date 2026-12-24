import 'package:flutter/material.dart';
import 'package:lauschi/core/theme/app_theme.dart';

/// The search field on top of the tabs in "Inhalte entdecken". The X that
/// clears it shows as soon as there's text.
class CatalogSearchField extends StatelessWidget {
  const CatalogSearchField({
    required this.controller,
    required this.focusNode,
    required this.hintText,
    required this.onChanged,
    required this.onClear,
    super.key,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String hintText;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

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
              focusNode: focusNode,
              onChanged: onChanged,
              decoration: InputDecoration(
                hintText: hintText,
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon:
                    controller.text.trim().isNotEmpty
                        ? IconButton(
                          onPressed: onClear,
                          icon: const Icon(Icons.close_rounded),
                        )
                        : null,
              ),
            ),
      ),
    );
  }
}
