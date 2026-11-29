import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../main.dart';
import '../providers/settings_provider.dart';
import '../providers/trip_provider.dart';
import '../providers/update_check_provider.dart';
import '../app_version.dart';
import '../services/database_service.dart';
import '../services/bluetooth_trigger_service.dart';
import '../services/decimal_input.dart';
import '../services/log_service.dart';
import '../services/sensor_registry.dart';
import '../services/sheets_service.dart';
import '../models/app_settings.dart';
import '../models/location_zone.dart';
import '../widgets/main_bottom_nav.dart';
import '../widgets/update_banner.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

/// Sentinel for the dropdown's "off" item: DropdownButtonFormField cannot
/// carry a null value alongside non-null ones without losing the selection.
const String _noTriggerValue = '';

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  final _formKey = GlobalKey<FormState>();
  final _homeController = TextEditingController();
  final _kmRateController = TextEditingController();
  final _allowance6hController = TextEditingController();
  final _allowance10hController = TextEditingController();
  final _sheetTabController = TextEditingController();
  final _driverController = TextEditingController();

  /// The car-Bluetooth reminder. Held in local state and written straight
  /// through on selection rather than on "Tallenna": it is stored natively,
  /// where [CarBluetoothReceiver] can read it without a Flutter engine, so it
  /// does not travel with the rest of the form.
  List<PairedDevice> _pairedDevices = const [];
  String? _triggerAddress;
  bool _bluetoothSupported = false;
  bool _bluetoothPermitted = false;

  bool _saving = false;
  bool _signingIn = false;
  bool _signedIn = false;
  bool _creatingSheet = false;

  /// Name of the export spreadsheet, once it is known. Null until the file has
  /// been created in this session — the id alone is not worth showing.
  String? _sheetTitle;
  Map<int, double> _kmRates = {};
  bool _kmRatesExpanded = false;
  List<LocationZone> _locationZones = [];
  bool _zonesExpanded = false;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(settingsProvider);
    _homeController.text = settings.homeLocation;
    _kmRateController.text = settings.kmRate.toString();
    _allowance6hController.text = settings.allowance6h.toString();
    _allowance10hController.text = settings.allowance10h.toString();
    _sheetTabController.text = settings.sheetTab;
    _driverController.text = settings.driverName;
    _checkSignIn();
    _loadBluetooth();
    _loadKmRates();
    _loadZones();
  }

  Future<void> _loadBluetooth() async {
    final bt = ref.read(bluetoothTriggerServiceProvider);
    final supported = await bt.isSupported();
    final permitted = supported && await bt.hasPermission();
    final devices = permitted
        ? await bt.pairedDevices()
        : const <PairedDevice>[];
    final address = supported ? await bt.triggerAddress() : null;
    if (!mounted) return;
    setState(() {
      _bluetoothSupported = supported;
      _bluetoothPermitted = permitted;
      _pairedDevices = devices;
      _triggerAddress = address;
    });
  }

  /// "Nearby devices" is only worth asking for at the moment the driver
  /// reaches for this setting — it buys nothing anywhere else in the app.
  Future<void> _grantBluetooth() async {
    final granted = await ref
        .read(bluetoothTriggerServiceProvider)
        .requestPermission();
    if (!mounted) return;
    if (granted) {
      await _loadBluetooth();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Lupa laitteiden hakuun evättiin')),
      );
    }
  }

  Future<void> _chooseTriggerDevice(String? address) async {
    await ref.read(bluetoothTriggerServiceProvider).setTriggerAddress(address);
    if (!mounted) return;
    setState(() => _triggerAddress = address);
  }

  Future<void> _loadKmRates() async {
    _kmRates = await DatabaseService.getAllKmRates();
    if (mounted) setState(() {});
  }

  Future<void> _loadZones() async {
    _locationZones = await DatabaseService.getAllLocationZones();
    if (mounted) setState(() {});
  }

  Future<void> _checkSignIn() async {
    final sheets = ref.read(sheetsServiceProvider);
    _signedIn = await sheets.isSignedIn;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _homeController.dispose();
    _kmRateController.dispose();
    _allowance6hController.dispose();
    _allowance10hController.dispose();
    _sheetTabController.dispose();
    _driverController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Asetukset')),
      bottomNavigationBar: const MainBottomNav(selectedIndex: 3),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // Perustiedot
            Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Perustiedot',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextFormField(
                      controller: _homeController,
                      decoration: const InputDecoration(
                        labelText: 'Kotiosoite',
                        hintText: 'Esim. Koti',
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: _driverController,
                      decoration: const InputDecoration(
                        labelText: 'Kuljettajan nimi',
                        hintText: 'Oma nimi',
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            // Korvaukset
            Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Korvaukset',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextFormField(
                      controller: _kmRateController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
                      ],
                      decoration: const InputDecoration(
                        labelText: 'Km-korvaus (€/km)',
                        suffixText: '€/km',
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: _allowance6hController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
                      ],
                      decoration: const InputDecoration(
                        labelText: 'Päiväraha (yli 6h)',
                        suffixText: '€',
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: _allowance10hController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
                      ],
                      decoration: const InputDecoration(
                        labelText: 'Päiväraha (yli 10h)',
                        suffixText: '€',
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            ExpansionTile(
              title: const Text('Aiemmat km-korvaukset'),
              subtitle: Text('${_kmRates.length} vuodelle tallennettu'),
              initiallyExpanded: _kmRatesExpanded,
              onExpansionChanged: (v) => _kmRatesExpanded = v,
              children: [
                ..._kmRates.entries.map((e) => _buildKmRateRow(e.key, e.value)),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: OutlinedButton.icon(
                    onPressed: () => _showAddKmRateDialog(),
                    icon: const Icon(Symbols.add, size: 18),
                    label: const Text('Lisää vuosi'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            // Sijaintialueet
            Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Sijaintialueet',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    ExpansionTile(
                      title: const Text('Tallennetut sijainnit'),
                      subtitle: Text('${_locationZones.length} aluetta'),
                      initiallyExpanded: _zonesExpanded,
                      onExpansionChanged: (v) => _zonesExpanded = v,
                      children: [
                        ..._locationZones.map(
                          (z) => ListTile(
                            dense: true,
                            title: Text(z.name),
                            subtitle: Text(
                              '${z.radiusMeters.toStringAsFixed(0)} m',
                            ),
                            trailing: IconButton(
                              icon: const Icon(Symbols.delete, size: 18),
                              tooltip: 'Poista sijainti',
                              onPressed: () => _deleteZone(z),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: OutlinedButton.icon(
                            onPressed: _addZone,
                            icon: const Icon(Symbols.add, size: 18),
                            label: const Text('Lisää nykyinen sijainti'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            // Google Sheets
            Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Google Sheets',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    _buildSheetsAuthButton(),
                    const SizedBox(height: 16),
                    _buildSpreadsheetRow(),
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: _sheetTabController,
                      decoration: const InputDecoration(
                        labelText: 'Välilehden nimi',
                        hintText: 'Esim. Taulukko1',
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            _buildBluetoothCard(context),
            const SizedBox(height: 16),
            // Vianmääritys
            Card(
              child: Column(
                children: [
                  const _SensorDiagnosticsTile(),
                  const Divider(height: 1),
                  SwitchListTile(
                    title: const Text('Virheloki'),
                    subtitle: const Text('Tallentaa lokitiedoston puhelimeen'),
                    value: ref.watch(settingsProvider).debugLogging,
                    onChanged: (v) async {
                      await ref.read(settingsProvider.notifier).update({
                        'debug_logging': v ? '1' : '0',
                      });
                      LogService().setEnabled(v);
                      if (v) {
                        await LogService().init(enabled: true);
                      }
                      if (!mounted) return;
                      setState(() {});
                    },
                  ),
                  if (ref.watch(settingsProvider).debugLogging)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _shareLogs,
                              icon: const Icon(Symbols.share),
                              label: const Text('Jaa loki'),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _copyLogsToDownloads,
                              icon: const Icon(Symbols.download),
                              label: const Text('Tallenna tiedot'),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            // Tietoja + päivitysten tarkistus
            Card(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    title: const Text('Sovelluksen versio'),
                    subtitle: Text(appVersion),
                    leading: const Icon(Symbols.info),
                  ),
                  const Divider(height: 1),
                  _UpdateCheckTile(),
                ],
              ),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _saving ? null : _save,
              icon: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Symbols.save),
              label: Text(_saving ? 'Tallennetaan...' : 'Tallenna'),
            ),
          ],
        ),
      ),
    );
  }

  /// Settings → Muistutus Bluetoothista: which paired device's connect and
  /// disconnect should prompt a trip to be logged.
  ///
  /// A car that pairs on ignition is the best start-of-drive signal available
  /// to the app, and the best-timed one — the driver is looking straight at
  /// the odometer when it fires. It costs nothing to watch for, which is why
  /// this exists where GPS auto-detection did not (#51).
  ///
  /// The conditions are stated in the card because they are invisible
  /// otherwise: a driver who runs an errand on Saturday and gets no prompt
  /// should be able to see that this is the rule and not a fault.
  Widget _buildBluetoothCard(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Muistutus Bluetoothista',
              style: theme.textTheme.titleSmall?.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Muistuta arkisin kirjaamaan ajo, kun auton Bluetooth '
              'yhdistyy tai yhteys katkeaa. Muistutus jää väliin, jos ajo on '
              'jo aloitettu tai päätetty sovelluksessa.',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            if (!_bluetoothSupported)
              Text('Laite ei tue Bluetoothia', style: theme.textTheme.bodySmall)
            else if (!_bluetoothPermitted)
              // Nothing can be listed without "Nearby devices", so the button
              // replaces the picker rather than sitting under an empty one.
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  icon: const Icon(Symbols.bluetooth, size: 18),
                  label: const Text('Salli laitteiden haku'),
                  onPressed: _grantBluetooth,
                ),
              )
            else
              DropdownButtonFormField<String>(
                key: const ValueKey('bluetooth_trigger_device'),
                initialValue: _knownTriggerAddress,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Laite',
                  border: OutlineInputBorder(),
                ),
                items: [
                  const DropdownMenuItem<String>(
                    value: _noTriggerValue,
                    child: Text('Ei käytössä'),
                  ),
                  for (final device in _pairedDevices)
                    DropdownMenuItem<String>(
                      value: device.address,
                      child: Text(
                        device.label,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (value) => _chooseTriggerDevice(
                  value == _noTriggerValue ? null : value,
                ),
              ),
            if (_bluetoothPermitted && _pairedDevices.isEmpty) ...[
              const SizedBox(height: 8),
              Text(
                'Ei laitepareja. Yhdistä auto ensin Androidin '
                'Bluetooth-asetuksissa.',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// The dropdown's current value. A stored address whose device is no longer
  /// paired is not among the items, and handing DropdownButton a value it has
  /// no item for throws — so an unpaired car reads as "Ei käytössä" until the
  /// driver picks again.
  String get _knownTriggerAddress {
    final address = _triggerAddress;
    if (address == null) return _noTriggerValue;
    return _pairedDevices.any((d) => d.address == address)
        ? address
        : _noTriggerValue;
  }

  Widget _buildSheetsAuthButton() {
    if (_signedIn) {
      // The label takes the slack rather than a Spacer: with three rigid
      // children this Row overflows a narrow card (248 dp on a small phone),
      // and letting the label ellipsize is the only child that can give.
      return Row(
        children: [
          const Icon(Symbols.check_circle, color: Colors.green, size: 20),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              'Kirjautunut Googleen',
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TextButton(onPressed: _signOut, child: const Text('Kirjaudu ulos')),
        ],
      );
    }
    return OutlinedButton.icon(
      onPressed: _signingIn ? null : _signIn,
      icon: _signingIn
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Symbols.login),
      label: Text(_signingIn ? 'Kirjaudutaan...' : 'Kirjaudu Googleen'),
    );
  }

  Future<void> _signIn() async {
    setState(() => _signingIn = true);
    try {
      final sheets = ref.read(sheetsServiceProvider);
      await sheets.signIn();
      _signedIn = true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Kirjautuminen epäonnistui: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _signingIn = false);
    }
  }

  Future<void> _signOut() async {
    final sheets = ref.read(sheetsServiceProvider);
    await sheets.signOut();
    _signedIn = false;
    if (mounted) setState(() {});
  }

  /// The export spreadsheet, or the button that creates it.
  ///
  /// There is no "paste an id" field and no Drive file picker any more: the
  /// `drive.file` scope only grants access to files this app created itself,
  /// so creating the spreadsheet *is* how access is obtained. That single
  /// non-sensitive scope is what lets the app ship without Google's
  /// verification review.
  Widget _buildSpreadsheetRow() {
    final sheetId = ref.watch(settingsProvider).sheetId;

    if (sheetId.isEmpty) {
      return Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.tonalIcon(
          onPressed: (_signedIn && !_creatingSheet) ? _createSpreadsheet : null,
          icon: _creatingSheet
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Symbols.add_chart),
          label: Text(
            _creatingSheet ? 'Luodaan...' : 'Luo taulukko Google Driveen',
          ),
        ),
      );
    }

    return Row(
      children: [
        const Icon(Symbols.table_chart, size: 20),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Vientitaulukko',
                style: Theme.of(context).textTheme.labelSmall,
              ),
              Text(
                _sheetTitle ?? SheetsService.defaultSpreadsheetTitle,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
        IconButton(
          tooltip: 'Kopioi linkki',
          icon: const Icon(Symbols.link),
          onPressed: () async {
            await Clipboard.setData(
              ClipboardData(text: SheetsService.urlFor(sheetId)),
            );
            if (!mounted) return;
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(const SnackBar(content: Text('Linkki kopioitu')));
          },
        ),
      ],
    );
  }

  Future<void> _createSpreadsheet() async {
    setState(() => _creatingSheet = true);
    try {
      final sheets = ref.read(sheetsServiceProvider);
      final tab = _sheetTabController.text.trim().isEmpty
          ? const AppSettings().sheetTab
          : _sheetTabController.text.trim();
      final target = await sheets.createSpreadsheet(tabName: tab);
      await ref.read(settingsProvider.notifier).update({
        'sheet_id': target.id,
        'sheet_tab': tab,
      });
      _sheetTitle = target.title;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Taulukon luonti epäonnistui: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _creatingSheet = false);
    }
  }

  Future<void> _addZone() async {
    final locationService = ref.read(locationServiceProvider);
    try {
      final hasPerm = await locationService.hasPermission();
      if (!hasPerm) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Sijaintilupaa ei myönnetty')),
          );
        }
        return;
      }

      final pos = await locationService.getCurrentPosition();
      if (pos == null) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('Sijaintia ei saatu')));
        }
        return;
      }

      final nameCtrl = TextEditingController();
      final radiusCtrl = TextEditingController(text: '200');

      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Lisää sijaintialue'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Nimi',
                  hintText: 'esim. Koti, Toimisto',
                ),
                autofocus: true,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: radiusCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(
                  labelText: 'Säde (metriä)',
                  suffixText: 'm',
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Sijainti: ${pos.latitude.toStringAsFixed(4)}, ${pos.longitude.toStringAsFixed(4)}',
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Peruuta'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Lisää'),
            ),
          ],
        ),
      );

      if (ok == true && nameCtrl.text.trim().isNotEmpty) {
        final radius = parseDecimalOr(radiusCtrl.text, 200);
        await DatabaseService.insertLocationZone(
          LocationZone(
            name: nameCtrl.text.trim(),
            latitude: pos.latitude,
            longitude: pos.longitude,
            radiusMeters: radius,
            createdAt: DateTime.now().toIso8601String(),
          ),
        );
        await _loadZones();
        await ref.read(tripProvider.notifier).mirrorHomeZone();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Sijaintia ei saatu: $e')));
      }
    }
  }

  Future<void> _deleteZone(LocationZone zone) async {
    if (zone.id == null) return;
    await DatabaseService.deleteLocationZone(zone.id!);
    await _loadZones();
    await ref.read(tripProvider.notifier).mirrorHomeZone();
  }

  Widget _buildKmRateRow(int year, double rate) {
    return ListTile(
      dense: true,
      title: Text('$year'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '${rate.toStringAsFixed(2)} €/km',
            style: TextStyle(color: Theme.of(context).colorScheme.primary),
          ),
          const SizedBox(width: 8),
          IconButton(
            icon: const Icon(Symbols.edit, size: 18),
            tooltip: 'Muokkaa km-korvausta',
            onPressed: () => _editKmRate(year, rate),
          ),
          IconButton(
            icon: const Icon(Symbols.delete, size: 18),
            tooltip: 'Poista km-korvaus',
            onPressed: () => _deleteKmRate(year),
          ),
        ],
      ),
    );
  }

  Future<void> _showAddKmRateDialog() async {
    final yearCtrl = TextEditingController(text: '${DateTime.now().year}');
    final rateCtrl = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Lisää km-korvaus'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: yearCtrl,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(labelText: 'Vuosi'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: rateCtrl,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
              ],
              decoration: const InputDecoration(
                labelText: 'Km-korvaus (€/km)',
                suffixText: '€/km',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Peruuta'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Lisää'),
          ),
        ],
      ),
    );

    if (ok == true) {
      final year = int.tryParse(yearCtrl.text.trim());
      final rate = parseDecimal(rateCtrl.text);
      if (year != null && rate != null) {
        await DatabaseService.upsertKmRate(year, rate);
        await _loadKmRates();
      }
    }
  }

  Future<void> _editKmRate(int year, double currentRate) async {
    final rateCtrl = TextEditingController(text: currentRate.toString());

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Muokkaa km-korvausta $year'),
        content: TextField(
          controller: rateCtrl,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
          ],
          decoration: const InputDecoration(
            labelText: 'Km-korvaus (€/km)',
            suffixText: '€/km',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Peruuta'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Tallenna'),
          ),
        ],
      ),
    );

    if (ok == true) {
      final rate = parseDecimal(rateCtrl.text);
      if (rate != null) {
        await DatabaseService.upsertKmRate(year, rate);
        await _loadKmRates();
      }
    }
  }

  Future<void> _deleteKmRate(int year) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Poista km-korvaus'),
        content: Text('Poistetaanko km-korvaus vuodelle $year?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Peruuta'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('Poista'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      await DatabaseService.deleteKmRate(year);
      await _loadKmRates();
    }
  }

  Future<void> _copyLogsToDownloads() async {
    final logService = LogService();
    final content = await logService.readLogs();
    final srcPath = logService.logPath;
    if (srcPath == null) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Lokitiedostoa ei löydy')));
      }
      return;
    }

    try {
      final dir = await getApplicationDocumentsDirectory();
      final destPath = '${dir.path}/kilometrikorvaus.log';
      final dest = File(destPath);
      await dest.writeAsString(content);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Tallennettu: $destPath')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Tallennus epäonnistui: $e')));
      }
    }
  }

  Future<void> _shareLogs() async {
    final logService = LogService();
    final content = await logService.readLogs();
    final path = logService.logPath;
    if (path == null) return;

    // Write to a shareable temp file
    final tempPath =
        '${(await getApplicationDocumentsDirectory()).path}/kilometrikorvaus_export.log';
    final file = File(tempPath);
    await file.writeAsString(content);

    await SharePlus.instance.share(
      ShareParams(files: [XFile(tempPath)], text: 'Kilometrikorvaus debug log'),
    );
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      final kmRateStr = _kmRateController.text.replaceAll(',', '.');
      final a6hStr = _allowance6hController.text.replaceAll(',', '.');
      final a10hStr = _allowance10hController.text.replaceAll(',', '.');

      final notifier = ref.read(settingsProvider.notifier);
      await notifier.update({
        'home_location': _homeController.text.trim(),
        'km_rate': kmRateStr,
        'allowance_6h': a6hStr,
        'allowance_10h': a10hStr,
        'sheet_tab': _sheetTabController.text.trim(),
        'driver_name': _driverController.text.trim(),
      });
      // Sync current year rate to km_rates table
      final currentYear = DateTime.now().year;
      final parsedRate = parseDecimalOr(_kmRateController.text, 0.55);
      await notifier.saveKmRate(currentYear, parsedRate);
      // The home name may have changed, and with it which known location
      // the car reminder treats as home.
      await ref.read(tripProvider.notifier).mirrorHomeZone();

      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Asetukset tallennettu')));
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}

/// "Tarkista päivitykset" row: kicks off a fresh check against the
/// GitHub-hosted manifest, then surfaces the result inline — either
/// "Sovellus on ajan tasalla" or "Päivitys saatavilla" with an
/// install button.
class _UpdateCheckTile extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(updateCheckProvider);
    final downloadProgress = ref.watch(updateDownloadProgressProvider);
    final theme = Theme.of(context);

    String resultLine;
    Color? resultColor;
    Widget? trailing;

    // Use `valueOrNull` (not `state.value`) — the latter re-throws when
    // state is AsyncError, which would crash the Settings rebuild if
    // the manifest is unreachable.
    final info = state.valueOrNull;
    if (downloadProgress != null) {
      // A download is in flight — show progress instead of the install button
      // so the tile doesn't look frozen while the APK downloads.
      resultLine = 'Ladataan päivitystä…';
      trailing = UpdateDownloadIndicator(progress: downloadProgress);
    } else if (state.isLoading) {
      resultLine = 'Tarkistetaan...';
      trailing = const SizedBox(
        width: 20,
        height: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    } else if (state.hasError) {
      resultLine = 'Tarkistus epäonnistui';
      resultColor = theme.colorScheme.error;
    } else if (info != null) {
      resultLine =
          'Päivitys saatavilla: v${info.version} (build ${info.buildNumber})';
      trailing = FilledButton(
        onPressed: () => ref.read(updateCheckProvider.notifier).install(),
        child: const Text('Asenna'),
      );
    } else {
      resultLine = 'Sovellus on ajan tasalla';
    }

    return ListTile(
      leading: const Icon(Symbols.system_update),
      title: const Text('Tarkista päivitykset'),
      subtitle: Text(resultLine, style: TextStyle(color: resultColor)),
      trailing:
          trailing ??
          IconButton(
            icon: const Icon(Symbols.refresh),
            tooltip: 'Tarkista uudelleen',
            onPressed: state.isLoading
                ? null
                : () => ref.read(updateCheckProvider.notifier).check(),
          ),
      // Disable re-checking while loading or while a download is in flight.
      onTap: (state.isLoading || downloadProgress != null)
          ? null
          : () => ref.read(updateCheckProvider.notifier).check(),
    );
  }
}

/// What the app is making the phone do, right now.
///
/// Android's per-app battery screen says the GPS was on for eight hours; it
/// never says which of the app's two location requests asked for it, and the
/// cheap one delivers nothing from a parked car — so it can be held all day
/// without leaving a trace in the log. This tile is the answer to "who is
/// holding it", one tap from the home screen and with no cable involved.
///
/// Reads [SensorRegistry] on a ticker rather than watching a provider: the
/// holders are plain services, and a battery question is asked in minutes, so
/// a rebuild every few seconds is both enough and cheap.
class _SensorDiagnosticsTile extends StatefulWidget {
  const _SensorDiagnosticsTile();

  @override
  State<_SensorDiagnosticsTile> createState() => _SensorDiagnosticsTileState();
}

class _SensorDiagnosticsTileState extends State<_SensorDiagnosticsTile> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final registry = SensorRegistry();
    final held = registry.heldSince;
    final now = DateTime.now();
    final theme = Theme.of(context);

    return ListTile(
      title: const Text('Anturien käyttö'),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          if (held.isEmpty)
            Text('Ei mitään käynnissä', style: theme.textTheme.bodyMedium)
          else
            ...held.entries.map(
              (e) => Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  '${e.key.label} — '
                  '${SensorRegistry.formatDuration(now.difference(e.value))}',
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
