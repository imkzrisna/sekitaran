import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:sekitaran/core/app_confirm_dialog.dart';

/// Satu baris barang: nama dan harga.
class MenuItemEntry {
  final name = TextEditingController();
  final price = TextEditingController();
  final nameFocus = FocusNode();

  bool get isEmpty => name.text.trim().isEmpty && price.text.trim().isEmpty;

  void dispose() {
    name.dispose();
    price.dispose();
    nameFocus.dispose();
  }
}

/// Satu kategori (mis. "Makanan Berat") beserta barang di dalamnya.
class MenuSectionEntry {
  final title = TextEditingController();
  final titleFocus = FocusNode();
  final items = <MenuItemEntry>[MenuItemEntry()];

  bool get hasAnyItem => items.any((e) => !e.isEmpty);

  void dispose() {
    title.dispose();
    titleFocus.dispose();
    for (final e in items) {
      e.dispose();
    }
  }
}

class MenuSectionsController extends ChangeNotifier {
  MenuSectionsController() {
    sections.add(MenuSectionEntry());
  }

  static const maxSections = 8;
  static const maxItemsPerSection = 30;
  static const maxItemsTotal = 60;

  final sections = <MenuSectionEntry>[];
  bool _disposed = false;

  int get itemCount => sections.fold(0, (n, s) => n + s.items.length);
  bool get canAddSection => sections.length < maxSections;
  bool canAddItem(MenuSectionEntry s) =>
      s.items.length < maxItemsPerSection && itemCount < maxItemsTotal;

  void _afterFrame(void Function() run) {
    WidgetsBinding.instance.addPostFrameCallback((_) => run());
  }

  void _focusLater(FocusNode node) {
    _afterFrame(() {
      if (!_disposed && node.context != null) node.requestFocus();
    });
  }

  void addSection() {
    if (!canAddSection) return;
    final s = MenuSectionEntry();
    sections.add(s);
    notifyListeners();
    _focusLater(s.titleFocus);
  }

  void removeSection(MenuSectionEntry s) {
    if (sections.length <= 1) return;
    if (sections.remove(s)) {
      notifyListeners();
      _afterFrame(s.dispose); // dibuang setelah field-nya lepas dari layar
    }
  }

  void addItem(MenuSectionEntry s) {
    if (!canAddItem(s)) return;
    final e = MenuItemEntry();
    s.items.add(e);
    notifyListeners();
    _focusLater(e.nameFocus);
  }

  void removeItem(MenuSectionEntry s, MenuItemEntry e) {
    if (s.items.length <= 1) return;
    if (s.items.remove(e)) {
      notifyListeners();
      _afterFrame(e.dispose);
    }
  }

  static String _norm(String v) =>
      v.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  bool isDuplicateTitle(MenuSectionEntry s) {
    final t = _norm(s.title.text);
    if (t.isEmpty) return false;
    return sections.any((o) => !identical(o, s) && _norm(o.title.text) == t);
  }

  /// Barang yang akan dikirim ke server, urut kategori lalu urut baris.
  List<Map<String, dynamic>> toPayload() {
    final out = <Map<String, dynamic>>[];
    for (final s in sections) {
      final title = s.title.text.trim();
      for (final e in s.items) {
        final name = e.name.text.trim();
        if (name.isEmpty) continue;
        out.add({
          'name': name,
          'kind': 'product',
          'price': e.price.text.replaceAll(RegExp(r'[^0-9]'), ''),
          if (title.isNotEmpty) 'section': title,
        });
      }
    }
    return out;
  }

  @override
  void dispose() {
    _disposed = true;
    for (final s in sections) {
      s.dispose();
    }
    super.dispose();
  }
}

/// Editor kategori + barang untuk Local Restaurant dan Grocery Store.
/// Letakkan di dalam Form halaman agar validasinya ikut berjalan.
class MenuSectionsEditor extends StatelessWidget {
  const MenuSectionsEditor({
    super.key,
    required this.controller,
    required this.priceFormatters,
    this.isRestaurant = true,
  });

  final MenuSectionsController controller;
  final List<TextInputFormatter> priceFormatters;
  final bool isRestaurant;

  static const _green = Color(0xFF103D17);
  static const _ink = Color(0xFF252525);
  static const _bg = Color(0xFFF2F9F8);
  static const _border = Color(0xFFC9C9C9);
  static const _grey = Color(0xFF7A7A7A);
  static const _priceWidth = 108.0;
  static const _actionWidth = 32.0;

  // ---------- Validasi ----------

  String? _nameError(MenuSectionEntry s, MenuItemEntry e, int index) {
    final name = e.name.text.trim();
    final price = e.price.text.trim();
    if (name.isEmpty && price.isNotEmpty) {
      return isRestaurant ? 'Enter the menu name' : 'Enter the product name';
    }
    if (index == 0 &&
        name.isEmpty &&
        s.title.text.trim().isNotEmpty &&
        !s.hasAnyItem) {
      return 'Add at least one item';
    }
    return null;
  }

  String? _priceError(MenuItemEntry e) {
    if (e.price.text.trim().isEmpty && e.name.text.trim().isNotEmpty) {
      return 'Enter the price';
    }
    return null;
  }

  // ---------- Aksi ----------

  Future<void> _removeSection(BuildContext context, MenuSectionEntry s) async {
    if (s.hasAnyItem || s.title.text.trim().isNotEmpty) {
      final ok = await showConfirmDialog(
        context,
        title: 'Delete this category?',
        message: 'The category and all items in it will be removed.',
        confirmLabel: 'Delete',
        destructive: true,
        icon: Icons.delete_outline,
      );
      if (!ok || !context.mounted) return;
    }
    if (context.mounted) FocusScope.of(context).unfocus();
    controller.removeSection(s);
  }

  // ---------- Komponen ----------

  InputDecoration _decoration(
    String hint, {
    bool rupiah = false,
    bool dense = true,
  }) {
    OutlineInputBorder border(Color c) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: BorderSide(color: c, width: 1.2),
    );
    return InputDecoration(
      hintText: hint,
      hintStyle: GoogleFonts.poppins(
        color: const Color(0xFF9A9A9A),
        fontSize: 13.5,
        fontWeight: FontWeight.w300,
      ),
      errorStyle: GoogleFonts.poppins(fontSize: 11, color: Colors.red.shade700),
      errorMaxLines: 2,
      filled: true,
      fillColor: Colors.white,
      isDense: true,
      contentPadding: EdgeInsets.only(
        left: rupiah ? 0 : 12,
        right: 8,
        top: dense ? 12 : 14,
        bottom: dense ? 12 : 14,
      ),
      prefixIcon: rupiah
          ? Padding(
              padding: const EdgeInsets.only(left: 10, right: 4),
              child: Text(
                'Rp',
                style: GoogleFonts.poppins(fontSize: 12.5, color: _grey),
              ),
            )
          : null,
      prefixIconConstraints: rupiah
          ? const BoxConstraints(minWidth: 0, minHeight: 0)
          : null,
      enabledBorder: border(_border),
      focusedBorder: border(_green),
      errorBorder: border(Colors.red.shade400),
      focusedErrorBorder: border(Colors.red.shade400),
    );
  }

  Widget _iconAction(
    IconData icon,
    Color color,
    String tooltip,
    VoidCallback onTap, {
    double height = 44,
  }) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          width: _actionWidth,
          height: height,
          child: Icon(icon, size: 20, color: color),
        ),
      ),
    );
  }

  Widget _itemRow(MenuSectionEntry s, MenuItemEntry e, int index) {
    final canRemove = s.items.length > 1;
    return Padding(
      key: ObjectKey(e),
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: TextFormField(
              key: ObjectKey(e.name),
              controller: e.name,
              focusNode: e.nameFocus,
              textCapitalization: TextCapitalization.words,
              textInputAction: TextInputAction.next,
              inputFormatters: [LengthLimitingTextInputFormatter(80)],
              style: GoogleFonts.poppins(fontSize: 14, color: _ink),
              decoration: _decoration(isRestaurant ? 'Menu name' : 'Product'),
              validator: (_) => _nameError(s, e, index),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: _priceWidth,
            child: TextFormField(
              key: ObjectKey(e.price),
              controller: e.price,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.next,
              inputFormatters: priceFormatters,
              style: GoogleFonts.poppins(fontSize: 14, color: _ink),
              decoration: _decoration('Price', rupiah: true),
              validator: (_) => _priceError(e),
            ),
          ),
          SizedBox(
            width: _actionWidth,
            child: canRemove
                ? _iconAction(Icons.close, _grey, 'Remove item', () {
                    FocusScope.of(
                      // ignore: use_build_context_synchronously
                      e.nameFocus.context ?? NavigatorState().context,
                    );
                    controller.removeItem(s, e);
                  })
                : null,
          ),
        ],
      ),
    );
  }

  Widget _addItemButton(MenuSectionEntry s) {
    final can = controller.canAddItem(s);
    return Opacity(
      opacity: can ? 1 : 0.4,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: can ? () => controller.addItem(s) : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(2, 4, 8, 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.add, size: 18, color: _green),
              const SizedBox(width: 6),
              Text(
                isRestaurant ? 'Add menu item' : 'Add product',
                style: GoogleFonts.poppins(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: _green,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _section(BuildContext context, MenuSectionEntry s) {
    final canRemove = controller.sections.length > 1;
    return Container(
      key: ObjectKey(s),
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(10, 10, 4, 12),
      decoration: BoxDecoration(
        color: _bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _border.withValues(alpha: 0.7)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextFormField(
                  key: ObjectKey(s.title),
                  controller: s.title,
                  focusNode: s.titleFocus,
                  textCapitalization: TextCapitalization.words,
                  textInputAction: TextInputAction.next,
                  inputFormatters: [LengthLimitingTextInputFormatter(40)],
                  style: GoogleFonts.poppins(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: _ink,
                  ),
                  decoration: _decoration(
                    isRestaurant
                        ? 'Category (e.g. Main Dishes)'
                        : 'Category (e.g. Staples)',
                    dense: false,
                  ),
                  validator: (_) => controller.isDuplicateTitle(s)
                      ? 'This category already exists'
                      : null,
                ),
              ),
              SizedBox(
                width: _actionWidth,
                child: canRemove
                    ? _iconAction(
                        Icons.delete_outline,
                        Colors.red.shade400,
                        'Delete category',
                        () => _removeSection(context, s),
                        height: 48,
                      )
                    : null,
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (var i = 0; i < s.items.length; i++) _itemRow(s, s.items[i], i),
          _addItemButton(s),
        ],
      ),
    );
  }

  Widget _addSectionButton() {
    final can = controller.canAddSection;
    return Opacity(
      opacity: can ? 1 : 0.4,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: can ? controller.addSection : null,
        child: Container(
          width: double.infinity,
          margin: const EdgeInsets.only(top: 14),
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: _green, width: 1.2),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.add_circle_outline, size: 20, color: _green),
              const SizedBox(width: 8),
              Text(
                'Add category',
                style: GoogleFonts.poppins(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: _green,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final s in controller.sections) _section(context, s),
          _addSectionButton(),
          if (!controller.canAddSection)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'Up to ${MenuSectionsController.maxSections} categories per shop.',
                style: GoogleFonts.poppins(fontSize: 11.5, color: _grey),
              ),
            ),
        ],
      ),
    );
  }
}
