using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using Il2Cpp;
using Il2CppInterop.Runtime;
using Il2CppInterop.Runtime.InteropTypes;
using Il2CppInterop.Runtime.InteropTypes.Arrays;
using Il2CppSiNiSistar2.Lc;
using Il2CppSiNiSistar2.Manager;
using Il2CppSiNiSistar2.Manager.Gallery;
using Il2CppSiNiSistar2.Obj;
using Il2CppSiNiSistar2.UI.Gallery;
using Il2CppSystem.Collections.Generic;
using Il2CppSystem.Threading;
using MelonLoader;
using UnityEngine;
using UnityEngine.InputSystem;

namespace AllAbnormalMod;

/// <summary>AllAbnormalMod 主类：管理异常状态面板的生命周期、按需加载与状态等级读写。</summary>
public class Main : MelonMod
{
	// ───────────────────────── try/catch 约定 ─────────────────────────
	// 本文件里很多 catch 是**空**的，这是有意的，不是偷懒：
	// 模组活在游戏自己的主循环里，任何一处把异常抛出去都可能直接打断
	// 游戏的初始化或渲染 —— 那比「某个功能失效」严重得多。
	//
	// 统一原则：
	//   · 调用游戏侧接口（Il2Cpp 互操作）一律包 try：拿不到就当作没有，走降级分支；
	//   · 访问可能为 null 的 Unity 对象前先判空，判空本身失败也吞掉；
	//   · UI 写入失败只影响显示，绝不影响游戏逻辑。
	//
	// 因此**不要**往这些空 catch 里补日志：异常场景下它们可能每帧触发，
	// 而写日志是同步磁盘 IO（MelonLogger 还会抓调用栈），会把卡顿放大成雪崩。
	// 确实需要留痕的地方，都在 catch 外面单独判了状态、并且只打一次。

	private static string _modVersion;

	internal static readonly System.Collections.Generic.List<StatusRow> Rows = new System.Collections.Generic.List<StatusRow>();

	internal static GameObjectsRef UI;

	private const int ProtectionBarren = 825765986;

	private const int ProtectionLoss = 912668723;

	internal static readonly HashSet<int> UnavailableTypes = new HashSet<int>();

	// ───────────────────── 危险状态：警告 + 二次确认 ─────────────────────
	// 这些状态不是不能用，而是「开之前得想清楚」。所以统一做成：
	//   状态条上把名字染黄 → 点第一次只弹警告、不生效 → 名字染红 → 再点一次才真正挂上。
	// 关闭不受影响，照常直接关。
	//
	// 危险的出处分两类：
	//   ① 写进存档会让读档崩溃 —— v1.0.18 在真机上把 70 个状态全扫了一遍，
	//      带 SlipDamage / AutoDead / GameEnd 扩展的只有下面这 4 个。
	//      （早先按名字猜的那份 10 条名单实测 8 条误报、2 条漏报，已弃用。）
	//      读档时游戏会走 AbnormalSetup -> AddAbnormal(data, level, damageStack)，
	//      而存档里只存了「类型 + 等级」、没有伤害栈，这类状态会在这条路上空引用崩溃，
	//      异常打断整条异步链 —— 现象就是黑屏且按键全部失灵。
	//   ② 游戏 API 设置它会把玩家输入卡死，只能重启游戏 —— 早期实测。

	/// <summary>危险状态名单：typeId -> 给玩家看的危险原因。</summary>
	private static readonly System.Collections.Generic.Dictionary<int, string> RiskyStatuses = new System.Collections.Generic.Dictionary<int, string>
	{
		{ 895562034, "写进存档后读档会崩溃" },
		{ 858940217, "写进存档后读档会崩溃" },
		{ 926245473, "写进存档后读档会卡住" },
		{ 858927927, "写进存档后读档会卡住" },
		{ 1650800693, "设置后可能卡住输入，只能重启游戏" },
		{ 1630627383, "设置后可能卡住输入，只能重启游戏" },
		{ 912668513, "设置后可能卡住输入，只能重启游戏" }
	};

	/// <summary>运行时判定结果缓存：typeId -> 风险原因（存 null 表示「已判定为安全」）。</summary>
	private static readonly System.Collections.Generic.Dictionary<int, string> SaveRisks = new System.Collections.Generic.Dictionary<int, string>();

	/// <summary>本次游戏里已经提醒过的状态，避免同一个状态反复刷提示。</summary>
	private static readonly System.Collections.Generic.HashSet<int> RiskWarned = new System.Collections.Generic.HashSet<int>();

	/// <summary>正等着第二次确认的危险状态；0 表示当前没有。</summary>
	private static int _pendingConfirmType;

	/// <summary>「已挂状态里有高危项」这项检查的节流时间。</summary>
	private static float _riskNoticeCooldown;

	private static bool _loggedBlockedClick;

	private static string _lastTickError;

	private static float _lastTickErrorTime;

	private static float _tickCooldown;
	// 【v1.0.31】热路径异常上报的节流状态（ReportHotPathException 用）
	private static string _lastHotPathErrorKey;
	private static float _lastHotPathErrorTime;

	private static float _lastRefresh;

	/// <summary>
	/// 全部 70 个异常状态的类型 ID，顺序与游戏的 AbnormalType 枚举声明顺序一致。
	///
	/// 这张表是全模组的数据源头：RebuildActiveSet 靠它逐个数一遍「现在挂了哪些状态」，
	/// 面板的 70 行也照它来建。取值方式是用反编译工具读游戏程序集里的
	/// AbnormalType 枚举，再逐个配中文名（见 TypeNames.Table）。
	///
	/// ⚠ 游戏以后新增异常状态时，这里**不会**报错，只会静默少一两个 ——
	/// 升级游戏后需要重新对一遍枚举，把新 ID 补进来，同时把下面的 [70] 改掉。
	/// </summary>
	internal static readonly int[] AllTypeValues = new int[70]
	{
		825648481, 1681275188, 1684355129, 912668723, 926496313, 1630627383, 1647458103, 926037814, 1701143864, 1717855074,
		909664822, 892745521, 895562034, 960050227, 1630561332, 959538532, 1667393074, 926036019, 1650681443, 926245473,
		812003637, 875902512, 909140581, 946092089, 862086243, 1650811237, 912668513, 926180450, 960049207, 825765986,
		895628336, 1697985080, 959930726, 876032055, 909522533, 959853109, 875574114, 1650603577, 875651684, 875968056,
		842555749, 892429874, 811819831, 1650800693, 926038369, 892483896, 828585015, 909468724, 1681340722, 926363747,
		943206711, 1630613811, 892483891, 1647457636, 858940217, 959721780, 1647863137, 862270521, 808858210, 1664234806,
		842283320, 1698181682, 892940601, 825373751, 926180454, 862074214, 858927927, 962880824, 862335028, 1664246113
	};

	private static bool _signatureLoggedLoad;

	private static readonly HashSet<int> _loadRequested = new HashSet<int>();

	private static readonly HashSet<int> _activeTypes = new HashSet<int>();

	private static int _lastActiveCount = -1;

	private static bool _activeSetDirty;

	private static readonly System.Collections.Generic.Dictionary<int, int> _loadAttempts = new System.Collections.Generic.Dictionary<int, int>();

	private static readonly System.Collections.Generic.Dictionary<int, float> _loadRequestTime = new System.Collections.Generic.Dictionary<int, float>();

	private const int MaxAutoLoadAttempts = 8;

	// ===== 跨场景保留（v1.0.35 新增，玩家要求）=====
	// 游戏切场景时会调 AbnormalList.OnBeforeChangeSceneReset() 清掉一部分状态，那是作者写死的机制。
	// 这个开关让人为地把它保留下来。默认关，不动原行为。
	// 开了之后仍然排除 RiskyStatuses 那 7 个（写进存档会崩/卡、或锁输入）——
	// 「永久携带」那类状态等于「永久卡死」，比切场景消失严重得多。
	private static bool _keepAcrossScene;

	// 切场景前抓的快照：typeId -> level。只放「切之前确实挂着」的。
	private static readonly System.Collections.Generic.Dictionary<int, int> _carrySnapshot = new System.Collections.Generic.Dictionary<int, int>();

	// 上次抓快照的时刻，用来节流。
	private static float _carrySnapshotAt;

	// 快照间隔（秒）。1.5 秒够密，能抓住切场景前的状态；又不至于每帧扫 70 个类型。
	private const float CarrySnapshotInterval = 1.5f;

	// 切场景后「还没恢复成功」的标记。
	// 为什么需要它：OnSceneWasLoaded 触发的那一刻 ManagerList.PlayerStatus 往往还是 null
	// （实测 scene loaded 与 API 就绪差约 70 毫秒），GetAbnormalList() 会返回 null。
	// 没有这个标记的话，一次拿不到就永久放弃 —— 玩家开了 F8 也带不过去。
	private static bool _carryPending;

	// 上次尝试恢复的时刻，用来节流（0.5 秒试一次，不每帧打 native 调用）。
	private static float _carryRetryAt;

	// 恢复重试次数上限。正常情况下 1~2 次就成，留 40 次足够；
	// 兜的是「API 永远不就绪」这种异常场景，避免无限重试。
	private const int CarryRestoreMaxRetries = 40;

	// 已经重试过几次。
	private static int _carryRetryCount;

	private const float LoadWaitTimeout = 8f;

	private const int MaxNameScanLevel = 20;

	private static bool _apiChecked;

	private static bool _apiGalleryChecked;

	private static float _buildCooldownUntil;

	private static int _buildFailCount;

	internal static bool PanelVisible;

	internal static int OpenedFrame = -1;

	internal static int ClosedFrame = -1;

	private static bool _suppressAutoShow;

	private static float _hintWarnUntil;

	private const float HintWarnSeconds = 6f;

	private static GalleryConditionUI _condCached;

	private static float _condSearchCooldown;

	private static readonly System.Collections.Generic.List<CanvasGroup> _condGroups = new System.Collections.Generic.List<CanvasGroup>();

	private static GalleryConditionUI _condGroupsOwner;

	private static int _selectedIndex;

	private static bool _hasSelectedUi;

	private static readonly Color StateOnColor = new Color(0.45f, 1f, 0.6f, 1f);

	private static readonly Color StateOffColor = new Color(1f, 1f, 1f, 0.5f);

	private static readonly Color StateUnavailableColor = new Color(1f, 0.55f, 0.55f, 0.7f);

	private static readonly Color StateLoadingColor = new Color(0.75f, 0.78f, 0.85f, 0.65f);

	private static readonly Color NameNormalColor = new Color(1f, 1f, 1f, 0.95f);

	private static readonly Color NameBlockedColor = new Color(0.72f, 0.72f, 0.76f, 0.75f);

	/// <summary>危险状态的名字颜色（黄）：提醒玩家点它之前先存档。</summary>
	private static readonly Color NameRiskColor = new Color(1f, 0.84f, 0.36f, 1f);

	/// <summary>危险状态已经点过一次、正等第二次确认时的名字颜色（红）。</summary>
	private static readonly Color NameArmedColor = new Color(1f, 0.42f, 0.34f, 1f);

	private static readonly Color BgSelectedColor = new Color(0.55f, 0.45f, 0.25f, 0.97f);

	private static readonly Color BgOnColor = new Color(0.16f, 0.24f, 0.18f, 0.95f);

	private static readonly Color BgOffColor = new Color(0.13f, 0.16f, 0.22f, 0.92f);

	private static readonly string[] LvText = BuildLvTextTable(20);

	private const int CodeBlocked = -2;

	private const int CodeLoading = -1;

	private const int CodeFailed = -3;

	/// <summary>危险状态、还没开：状态栏显示 ! 而不是 OFF。</summary>
	private const int CodeRisky = -4;

	/// <summary>危险状态、已经点过一次等确认：状态栏显示 !! 并转红。</summary>
	private const int CodeRiskyArmed = -5;

	private static readonly HashSet<int> _rowErrLogged = new HashSet<int>();

	internal static readonly System.Collections.Generic.Dictionary<int, string> NameCache = new System.Collections.Generic.Dictionary<int, string>();

	private static float _lazyLoadCooldown;

	private static Keyboard _kbCache;

	private static float _kbRetryTime;

	private static int _lastLoggedKbId = int.MinValue;

	private static bool _kbNullWarned;

	private static string _lastOpenKeyErr;

	private static float _lastOpenKeyErrTime;

	private static bool _legacyInputUsable = true;

	private static float _lastActiveSyncTime;

	private static bool _quitting;

	/// <summary>模组版本号（Major.Minor.Build），取自程序集版本；读取失败时返回 “?”。</summary>
	internal static string ModVersion
	{
		get
		{
			if (_modVersion == null)
			{
				try
				{
					Version version = Assembly.GetExecutingAssembly().GetName().Version;
					_modVersion = version.Major + "." + version.Minor + "." + version.Build;
				}
				catch
				{
					_modVersion = "?";
				}
			}
			return _modVersion;
		}
	}

	/// <summary>屏蔽列表文件路径（Mods/AllAbnormalMod_blocked.txt）；取路径失败时返回 null。</summary>
	private static string BlockedFilePath
	{
		get
		{
			try
			{
				return Path.Combine(Environment.CurrentDirectory, "Mods", "AllAbnormalMod_blocked.txt");
			}
			catch
			{
				return null;
			}
		}
	}

	/// <summary>模组初始化：载入屏蔽列表、登记危险类型、初始化输入模块，并做签名自检。</summary>
	public override void OnInitializeMelon()
	{
		try
		{
			LoadBlockedList();
			// 危险状态改走「警告 + 二次确认」，不再当作不可用状态屏蔽。
			// 这里主动把它们从列表里剔除：旧版本的自己可能已经把它们写进 blocked.txt 了。
			foreach (int riskyType in RiskyStatuses.Keys)
			{
				UnavailableTypes.Remove(riskyType);
			}
			PanelInput.InitIl2Cpp();
			base.LoggerInstance.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Initialized. [Signature] 大赢经直插白皮赢道&汐蓝 [DYJ-CBWP-YD-XL]");
			// 签名自检：签名常量被第三方改动时给出告警。
			if (Signature.Assembled != "大赢经直插白皮赢道&汐蓝")
			{
				MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] signature self-check mismatch");
			}
		}
		catch (Exception ex)
		{
			MelonLogger.Error("[AllAbnormalMod][DYJ-CBWP-YD-XL] Init failed: " + ex.Message);
		}
	}

	/// <summary>从 Mods/AllAbnormalMod_blocked.txt 载入被屏蔽的状态类型（每行一个十进制 ID，# 之后为注释）。</summary>
	private static void LoadBlockedList()
	{
		try
		{
			string blockedFilePath = BlockedFilePath;
			if (blockedFilePath == null || !File.Exists(blockedFilePath))
			{
				return;
			}
			string[] lines = File.ReadAllLines(blockedFilePath);
			for (int i = 0; i < lines.Length; i++)
			{
				string lineText = lines[i].Trim();
				int commentIndex = lineText.IndexOf('#');
				if (commentIndex >= 0)
				{
					lineText = lineText.Substring(0, commentIndex).Trim();
				}
				if (lineText.Length != 0 && int.TryParse(lineText, out var typeId))
				{
					UnavailableTypes.Add(typeId);
				}
			}
			if (UnavailableTypes.Count > 0)
			{
				MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Loaded blocked status list: " + UnavailableTypes.Count + " entries.");
			}
		}
		// 屏蔽文件缺失或损坏时静默跳过，不能影响模组启动。
		catch
		{
		}
	}

	/// <summary>把无法通过游戏 API 设置的状态类型追加写入屏蔽文件。</summary>
	private static void SaveBlocked(int type)
	{
		try
		{
			string blockedFilePath = BlockedFilePath;
			if (blockedFilePath != null)
			{
				string directoryName = Path.GetDirectoryName(blockedFilePath);
				if (!string.IsNullOrEmpty(directoryName) && !Directory.Exists(directoryName))
				{
					Directory.CreateDirectory(directoryName);
				}
				if (!File.Exists(blockedFilePath))
				{
					File.AppendAllText(blockedFilePath, "# AllAbnormalMod by 大赢经直插白皮赢道&汐蓝 [DYJ-CBWP-YD-XL]" + Environment.NewLine);
					File.AppendAllText(blockedFilePath, "# 每行一个被屏蔽的状态类型 ID；删掉对应行即可重新启用。" + Environment.NewLine);
				}
				File.AppendAllText(blockedFilePath, type + "   # 已自动屏蔽（游戏接口无法设置该状态）[DYJ-CBWP-YD-XL]" + Environment.NewLine);
			}
		}
		// 写屏蔽文件失败（磁盘只读等）不应打断游戏流程。
		catch
		{
		}
	}

	/// <summary>把某一行标记为不可用；首次发现该类型时写入屏蔽文件并打印警告。</summary>
	private static void MarkUnavailable(StatusRow row)
	{
		if (row == null)
		{
			return;
		}
		int type = (int)row.Type;
		// 危险状态不做永久屏蔽：它们的定位是「能开，但得先看警告、再点第二下确认」。
		// 写进 blocked.txt 等于剥夺玩家再试一次的机会，而且下次启动还会读回来。
		if (IsRiskyStatus(type))
		{
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] risky status " + type + " could not be set this time; kept clickable (not blocked).");
			return;
		}
		row.Blocked = true;
		if (UnavailableTypes.Add(type))
		{
			SaveBlocked(type);
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] Status type " + type + " cannot be set through the game API; blocked (shown as x). Edit Mods/AllAbnormalMod_blocked.txt to unblock.");
		}
	}

	/// <summary>
	/// 【v1.0.31 新增】热路径（每帧调用）的异常上报：按 15 秒节流记一次，
	/// 并让调用方冷却 2 秒再试。取代原来的空 catch —— 空 catch 会把
	/// 持续异常变成「每帧构造异常 + 每帧吞掉」，既卡又永远查不出原因。
	/// </summary>
	private static void ReportHotPathException(string where, Exception ex)
	{
		_tickCooldown = Time.unscaledTime + 2f;
		string key = where + "|" + ex.GetType().Name;
		if (key != _lastHotPathErrorKey || Time.unscaledTime - _lastHotPathErrorTime > 15f)
		{
			_lastHotPathErrorKey = key;
			_lastHotPathErrorTime = Time.unscaledTime;
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] hot path " + where + " threw " + ex.GetType().Name + ": " + ex.Message);
		}
	}

	/// <summary>MelonLoader 每帧回调：带冷却地调用 Tick()，并把反复出现的异常降频打印。</summary>
	public override void OnUpdate()
	{
		if (_quitting)
		{
			return;
		}
		if (Time.unscaledTime < _tickCooldown)
		{
			return;
		}
		try
		{
			Tick();
		}
		catch (Exception ex)
		{
			// 出错后冷却 2 秒，避免每帧抛异常导致日志刷屏。
			_tickCooldown = Time.unscaledTime + 2f;
			string message = ex.Message;
			// 同一条错误信息 15 秒内只打印一次。
			if (message != _lastTickError || Time.unscaledTime - _lastTickErrorTime > 15f)
			{
				_lastTickError = message;
				_lastTickErrorTime = Time.unscaledTime;
				MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] Tick skipped (manager access restricted): " + message);
			}
		}
	}

	/// <summary>退出时释放所有行引用、名称缓存与 UI 引用，避免 IL2CPP 对象在卸载后被持有。</summary>
	public override void OnApplicationQuit()
	{
		if (_quitting)
		{
			return;
		}
		_quitting = true;
		try
		{
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] shutdown, releasing " + Rows.Count + " row refs. 大赢经直插白皮赢道&汐蓝");
		}
		catch
		{
		}
		try
		{
			for (int i = 0; i < Rows.Count; i++)
			{
				StatusRow statusRow = Rows[i];
				if (statusRow != null)
				{
					statusRow.Data = null;
					statusRow.NameText = null;
					statusRow.StateText = null;
					statusRow.Bg = null;
				}
			}
			Rows.Clear();
			NameCache.Clear();
			UI = null;
			_condCached = null;
			_condGroupsOwner = null;
			_condGroups.Clear();
			_kbCache = null;
			PanelBuilder.ClearPending();
		}
		catch
		{
		}
	}

	/// <summary>场景切换后重置按需加载缓存，让所有行重新拉取数据。</summary>
	public override void OnSceneWasLoaded(int buildIndex, string sceneName)
	{
		if (_quitting)
		{
			return;
		}
		try
		{
			ResetLoadCache();
			// 注意顺序：ResetLoadCache 会清 _activeTypes 与加载缓存，但**不能**清 _carrySnapshot ——
			// 那正是我们要拿来恢复的东西。所以恢复必须放在它后面。
			if (_keepAcrossScene)
			{
				// 每次切场景都是新的一轮，重试计数必须归零。
				// 不归零的后果：上一次切场景重试 40 次放弃后，计数停在 40；
				// 这一次如果 API 又没就绪，Tick 第一轮就会判定 >= 40 直接放弃，
				// 等于「只有第一次切场景会重试」。
				_carryRetryCount = 0;
				RestoreCarryOver();
			}
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] scene loaded (" + sceneName + ") -> on-demand cache reset, " + Rows.Count + " rows will reload. [大赢经直插白皮赢道&汐蓝]");
		}
		catch (Exception ex)
		{
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] ResetLoadCache failed: " + ex.Message);
		}
	}

	/// <summary>
	/// 【v1.0.35】场景卸载前抓一次快照。
	///
	/// 为什么要这个：游戏在切场景时会主动清掉一部分异常状态（AbnormalList.OnBeforeChangeSceneReset）。
	/// OnSceneWasLoaded 是「切完之后」才触发的，那时状态已经没了，抓不到。所以必须趁场景还在时先记下来。
	///
	/// 这里只是「再抓一次」当双保险 —— Tick 里每 1.5 秒也会抓，正常情况快照已经有了。
	/// 场景卸载这个时机游戏对象可能已经开始失效，所以整段包 try/catch，抓不到就沿用上一次的。
	/// </summary>
	public override void OnSceneWasUnloaded(int buildIndex, string sceneName)
	{
		if (_quitting || !_keepAcrossScene)
		{
			return;
		}
		if (_carryPending)
		{
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] snapshot on scene unload (" + sceneName + ") skipped: carry-over still pending, kept " + _carrySnapshot.Count + " entries.");
			return;
		}
		try
		{
			SnapshotForCarryOver();
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] scene unloaded (" + sceneName + "), captured " + _carrySnapshot.Count + " statuses for carry-over.");
		}
		catch (Exception ex)
		{
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] snapshot on scene unload failed: " + ex.Message);
		}
	}

	/// <summary>
	/// 全量扫一遍 70 个类型，把当前挂着的（level &gt; 0）记进快照。
	///
	/// 跳过 RiskyStatuses：那 7 个里有 4 个写进存档会崩/卡、3 个会锁输入。
	/// 「保留」它们等于「永久卡死」，比切场景消失严重得多。
	/// </summary>
	private static void SnapshotForCarryOver()
	{
		// 【v1.0.41 关键修复】Clear 必须放到「拿到 list 之后」，不能放开头。
		//
		// 原来的写法是开头就 Clear，然后判 list；一旦 list 为 null 直接 return ——
		// 快照已经被清空，等于把上一轮抓到的数据抹掉了。
		//
		// 这正好命中最要命的时机：OnSceneWasUnloaded 触发时场景正在卸载，
		// ManagerList.PlayerStatus 通常已经是 null，于是「切场景前那一抓」
		// 反而把 Tick 每 1.5 秒攒下的快照清成空的，恢复时自然 nothing to restore。
		AbnormalList list = GetAbnormalList();
		if (list == null)
		{
			// 拿不到就保持上一次的快照不动 —— 那才是切场景前最后一份有效数据。
			// 打一行日志，便于玩家报告「带不过去」时判断是不是走了这条分支。
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] snapshot skipped (manager not ready), kept " + _carrySnapshot.Count + " entries.");
			return;
		}
		_carrySnapshot.Clear();
		for (int i = 0; i < AllTypeValues.Length; i++)
		{
			int type = AllTypeValues[i];
			if (IsRiskyStatus(type) || UnavailableTypes.Contains(type))
			{
				continue;
			}
			int level = 0;
			try
			{
				level = list.GetAbnormalLevel((AbnormalType)type);
			}
			catch
			{
				level = 0;
			}
			if (level > 0)
			{
				_carrySnapshot[type] = level;
			}
		}
	}

	/// <summary>
	/// 切场景之后把快照里的状态按原等级重新挂上。
	///
	/// 已经挂着的（level &gt; 0）跳过 —— 有些状态游戏自己会保留，重复 Add 没有意义。
	/// 每个都单独 try/catch：一个失败不能影响其它状态恢复。
	/// </summary>
	private static void RestoreCarryOver()
	{
		if (_carrySnapshot.Count == 0)
		{
			// 没东西可恢复也要留一行 —— 否则玩家报告「开了没效果」时，我们分不清
			// 是「恢复逻辑没被调用」还是「本来就没有状态可带」。
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] carry-over: nothing to restore.");
			_carryPending = false;
			_carryRetryCount = 0;
			return;
		}
		AbnormalList list = GetAbnormalList();
		if (list == null)
		{
			// 场景刚加载时管理器常常还没就绪（实测差约 70ms）。不能就此放弃，
			// 标成 pending 让 Tick 隔 0.5 秒再试，最多 CarryRestoreMaxRetries 次。
			_carryPending = true;
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] carry-over deferred: manager not ready yet, will retry.");
			return;
		}
		// 走到这里说明成功了，清掉 pending 与重试计数。
		_carryPending = false;
		_carryRetryCount = 0;
		int restored = 0;
		int skipped = 0;
		int failed = 0;
		foreach (System.Collections.Generic.KeyValuePair<int, int> kv in _carrySnapshot)
		{
			int type = kv.Key;
			int level = kv.Value;
			// 快照建立时已排除危险状态，这里再挡一次 —— 防的是将来有人改坏 SnapshotForCarryOver。
			if (IsRiskyStatus(type) || UnavailableTypes.Contains(type))
			{
				continue;
			}
			try
			{
				if (list.GetAbnormalLevel((AbnormalType)type) > 0)
				{
					skipped++;
					continue;
				}
				int opposite = OppositeProtection(type);
				if (opposite != 0)
				{
					int oppLevel = list.GetAbnormalLevel((AbnormalType)opposite);
					if (oppLevel > 0)
					{
						list.RemoveAbnormal((AbnormalType)opposite);
						int oppLeft = list.GetAbnormalLevel((AbnormalType)opposite);
						if (oppLeft != 0)
						{
							failed++;
							MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] carry-over skipped protection type " + type + ": opposite type " + opposite + " remained at Lv" + oppLeft + ".");
							continue;
						}
						_activeTypes.Remove(opposite);
					}
				}
				list.AddAbnormal((AbnormalType)type, level);
				_activeTypes.Add(type);
				restored++;
			}
			catch (Exception ex)
			{
				failed++;
				MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] carry-over failed for type " + type + " (Lv" + level + "): " + ex.Message);
			}
		}
		if (restored > 0)
		{
			_activeSetDirty = true;
			if (UI != null)
			{
				UI.RowsDirty = true;
			}
		}
		MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] carry-over: restored " + restored + ", already present " + skipped + ", failed " + failed + ".");
	}

	/// <summary>
	/// 切换「跨场景保留」开关（面板里按 F8）。
	///
	/// 开的时候立刻抓一次快照，并且用红色提示玩家风险 —— 死亡类状态虽然被排除了，
	/// 但有些状态挂着会影响剧情推进，这个我们兜不住，得让玩家知道。
	/// </summary>
	internal static void ToggleCarryOver()
	{
		_keepAcrossScene = !_keepAcrossScene;
		// 先更新提示栏还原底稿，再弹 6 秒临时提示 —— 避免同帧覆写掉刚弹出的反馈文案。
		RefreshCarryHint();
		if (_keepAcrossScene)
		{
			_carrySnapshotAt = Time.unscaledTime;
			SnapshotForCarryOver();
			ShowHintWarning("跨场景保留已开启，当前挂着 " + _carrySnapshot.Count + " 个状态会被带到下个场景（危险状态已自动排除）", armed: true);
		}
		else
		{
			_carrySnapshot.Clear();
			_carryPending = false;
			_carryRetryCount = 0;
			ShowHintWarning("跨场景保留已关闭，切场景时状态恢复为游戏原本的行为");
		}
		MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] keep-across-scene = " + _keepAcrossScene + " (snapshot " + _carrySnapshot.Count + ").");
		RefreshActiveCount(force: true);
	}

	/// <summary>
	/// 把「跨场景保留」的开关状态拼到提示栏末尾（开的时候才拼，关的时候还原底稿）。
	///
	/// 提示栏会被 ShowHintWarning 临时占用（6 秒后由 RestoreHint 还原），
	/// RestoreHint 读的就是 CurrentHint —— 所以改这里等于改「还原之后长什么样」。
	/// 若当前仍在 6 秒提示期内，只更新底稿，不提前覆盖正在显示的警告。
	/// </summary>
	private static void RefreshCarryHint()
	{
		try
		{
			PanelBuilder.CurrentHint = PanelBuilder.BaseHint + (_keepAcrossScene ? "　【保留:开】" : "");
			if (UI != null && UI.HintText != null && (_hintWarnUntil <= 0f || Time.unscaledTime >= _hintWarnUntil))
			{
				UI.HintText.text = PanelBuilder.CurrentHint;
				UI.HintText.color = PanelBuilder.HintColor;
			}
		}
		catch
		{
		}
	}

	/// <summary>
	/// 推进跨场景保留的延迟恢复与周期快照；必须在面板显示判定之前执行，
	/// 否则玩家按 F8 后关掉面板游玩时永远不会恢复或更新快照。
	/// </summary>
	private static void StepCarryOver()
	{
		if (!_keepAcrossScene)
		{
			return;
		}
		if (_carryPending)
		{
			if (_carryRetryCount >= CarryRestoreMaxRetries)
			{
				_carryPending = false;
				MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] carry-over gave up after " + _carryRetryCount + " retries.");
			}
			else if (Time.unscaledTime - _carryRetryAt > 0.5f)
			{
				_carryRetryAt = Time.unscaledTime;
				_carryRetryCount++;
				try
				{
					RestoreCarryOver();
				}
				catch (Exception ex)
				{
					ReportHotPathException("RestoreCarryOver", ex);
				}
			}
		}
		if (!_carryPending && Time.unscaledTime - _carrySnapshotAt > CarrySnapshotInterval)
		{
			_carrySnapshotAt = Time.unscaledTime;
			try
			{
				SnapshotForCarryOver();
			}
			catch (Exception ex)
			{
				ReportHotPathException("SnapshotForCarryOver", ex);
			}
		}
	}


	/// <summary>重置按需加载状态、清空行的视觉缓存，并把 UI 标记为需要重建行。</summary>
	private static void ResetLoadCache()
	{
		_loadRequested.Clear();
		_loadAttempts.Clear();
		_loadRequestTime.Clear();
		_lazyLoadCooldown = 0f;
		_activeTypes.Clear();
		_activeSetDirty = true;
		// 换了场景就把「等待二次确认」也撤掉：跨场景还留着的话，
		// 玩家回来随手一点就直接开启了，等于二次确认被绕过。
		_pendingConfirmType = 0;
		_condCached = null;
		_condGroupsOwner = null;
		_condGroups.Clear();
		for (int i = 0; i < Rows.Count; i++)
		{
			StatusRow statusRow = Rows[i];
			if (statusRow != null)
			{
				statusRow.Data = null;
				statusRow.LastLv = -1;
				statusRow.LastStateCode = int.MinValue;
				statusRow.ModelLv = -1;
				statusRow.LastBgLv = -1;
				statusRow.LastSelected = false;
				statusRow.LastNameBlocked = false;
				statusRow.LastName = null;
			}
		}
		if (UI != null)
		{
			UI.RowsDirty = true;
		}
	}

	/// <summary>请求游戏按需加载某个异常类型的数据；已经请求过则直接返回 true。</summary>
	internal static bool EnsureTypeLoaded(AbnormalType type)
	{
		int typeId = (int)type;
		if (_loadRequested.Contains(typeId))
		{
			return true;
		}
		_loadRequested.Add(typeId);
		_loadRequestTime[typeId] = Time.unscaledTime;
		if (!_signatureLoggedLoad)
		{
			_signatureLoggedLoad = true;
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] on-demand loader active, first type " + typeId + " [大赢经直插白皮赢道&汐蓝]");
		}
		try
		{
			AbnormalManager abnormal = ManagerList.Abnormal;
			if (abnormal == null)
			{
				_loadRequested.Remove(typeId);
				_loadRequestTime.Remove(typeId);
				return false;
			}
			CancellationToken token = new CancellationToken();
			abnormal.LoadAbnormalData(type, token);
			return true;
		}
		catch
		{
			_loadRequested.Remove(typeId);
			_loadRequestTime.Remove(typeId);
			return false;
		}
	}

	/// <summary>读取指定类型的原始异常数据；过程中任何异常都当作拿不到数据处理。</summary>
	internal static AbnormalData TryGetData(AbnormalType type)
	{
		try
		{
			AbnormalManager abnormal = ManagerList.Abnormal;
			if (abnormal == null)
			{
				return null;
			}
			Il2CppSystem.Collections.Generic.Dictionary<AbnormalType, AbnormalOriginalWrapper> abnormalDict = abnormal.AbnormalDict;
			if (abnormalDict == null)
			{
				return null;
			}
			AbnormalOriginalWrapper wrapper = null;
			if (!abnormalDict.TryGetValue(type, out wrapper))
			{
				return null;
			}
			return wrapper?.OriginalData;
		}
		catch
		{
			return null;
		}
	}

	/// <summary>用户主动关闭面板：同时抑制自动弹出，避免同一帧又被自动打开。</summary>
	internal static void ClosePanelByUser()
	{
		PanelVisible = false;
		_suppressAutoShow = true;
		_pendingConfirmType = 0;
		// 记录关闭帧，避免同一帧内又被 Home/Delete/F9 立刻打开。
		ClosedFrame = Time.frameCount;
		if (UI != null)
		{
			UI.HideAuto();
		}
		MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Panel closed by Home/Delete/F9/Backspace.");
	}

	/// <summary>取得图鉴条件 UI（GalleryConditionUI）：优先用缓存，0.5 秒内只尝试搜索一次。</summary>
	private static GalleryConditionUI GetCond()
	{
		try
		{
			if (_condCached != null && _condCached.gameObject != null)
			{
				return _condCached;
			}
		}
		catch
		{
		}
		_condCached = null;
		// 0.5 秒内不重复搜索图鉴 UI，避免每帧遍历对象树。
		if (Time.unscaledTime < _condSearchCooldown)
		{
			return null;
		}
		_condSearchCooldown = Time.unscaledTime + 0.5f;
		try
		{
			GalleryManager gallery = ManagerList.Gallery;
			if (gallery == null)
			{
				return null;
			}
			GalleryUI galleryUI = gallery.GalleryUI;
			if (galleryUI == null)
			{
				return null;
			}
			_condCached = galleryUI.GalleryConditionUI;
			if (_condCached != null && !_apiGalleryChecked)
			{
				_apiGalleryChecked = true;
				MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] API check OK: Gallery UI chain available.");
			}
			return _condCached;
		}
		catch
		{
			return null;
		}
	}

	private static bool SafeIsAdded(InputDevice device)
	{
		try
		{
			return device != null && device.added;
		}
		catch
		{
			return false;
		}
	}

	private static void ReportOpenKeyException(string where, Exception ex)
	{
		string key = where + "|" + ex.GetType().Name + "|" + ex.Message;
		if (key != _lastOpenKeyErr || Time.unscaledTime - _lastOpenKeyErrTime > 15f)
		{
			_lastOpenKeyErr = key;
			_lastOpenKeyErrTime = Time.unscaledTime;
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] open-key check (" + where + ") failed: " + ex.GetType().Name + ": " + ex.Message);
		}
	}

	/// <summary>实时读取 Keyboard.current 并确认设备在线，避免多键盘热切换后抱住旧设备；异常时冷却 1 秒重试。</summary>
	private static Keyboard GetCachedKeyboard()
	{
		if (Time.unscaledTime < _kbRetryTime)
		{
			return SafeIsAdded(_kbCache) ? _kbCache : null;
		}
		try
		{
			Keyboard current = Keyboard.current;
			if (SafeIsAdded(current))
			{
				_kbCache = current;
				_kbNullWarned = false;
				int devId = 0;
				string devName = "Keyboard";
				try
				{
					devId = current.deviceId;
					if (!string.IsNullOrEmpty(current.displayName))
					{
						devName = current.displayName;
					}
				}
				catch
				{
				}
				if (devId != _lastLoggedKbId)
				{
					_lastLoggedKbId = devId;
					MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Keyboard active: " + devName + " (id=" + devId + ", added=True)");
				}
				return current;
			}
			_kbCache = null;
			if (UI != null && !_kbNullWarned)
			{
				_kbNullWarned = true;
				MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] Keyboard.current is unavailable or not added.");
			}
			return null;
		}
		catch (Exception ex)
		{
			_kbCache = null;
			_kbRetryTime = Time.unscaledTime + 1f;
			ReportOpenKeyException("GetKeyboard", ex);
			return null;
		}
	}

	/// <summary>面板主循环：负责面板重建、显示与隐藏、按需加载，以及行的节流刷新。</summary>
	private static void Tick()
	{
		if (_quitting)
		{
			return;
		}
		if (_hintWarnUntil > 0f && Time.unscaledTime >= _hintWarnUntil)
		{
			RestoreHint();
		}
		StepCarryOver();
		try
		{
			// 每帧最多构建 6 行，避免一次性生成大量 UI 造成卡顿。
			PanelBuilder.StepPendingRows(6);
		}
		catch (Exception ex)
		{
			// 【v1.0.31 修复】原来是空 catch：若这里每帧抛同一个异常，
			// 会变成每帧构造异常 + 每帧吞掉，既违背零帧率影响，也永久不留痕迹。
			// 现在按 15 秒节流记一次，并冷却 2 秒（与 OnUpdate 的策略一致）。
			ReportHotPathException("StepPendingRows", ex);
		}
		if (!_apiChecked)
		{
			try
			{
				if (ManagerList.PlayerStatus != null && ManagerList.PlayerStatus.AbnormalList != null)
				{
					_apiChecked = true;
					MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] API check OK: PlayerStatus / AbnormalList available.");
				}
			}
			catch
			{
			}
		}
		// 玩家在游戏设置里改了分辨率 -> 现有面板的尺寸是按旧分辨率算好的，必须销毁重建。
		// 否则从高分辨率切到低分辨率时面板会顶出屏幕：状态名左边被裁掉、列表只露几行。
		if (UI != null && UI.Root != null && PanelBuilder.WasBuiltForDifferentScreen())
		{
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Screen changed to " + Screen.width + "x" + Screen.height
				+ " (panel was built for " + PanelBuilder.BuiltScreenW + "x" + PanelBuilder.BuiltScreenH + "), rebuilding panel.");
			try
			{
				UnityEngine.Object.Destroy(UI.Root);
			}
			catch
			{
			}
			UI = null;
			PanelBuilder.ClearPending();
			Rows.Clear();
			_buildCooldownUntil = 0f;
			_buildFailCount = 0;
			// 面板是按旧分辨率建的，行全被丢弃、重建后会重新加载数据。
			// 加载状态必须一起清：否则上次「已放弃重试（8 次）」的类型会在新面板里
			// 一上来就显示 ✗，而且要等玩家手动点才会再试 —— 换个分辨率反而更糟。
			_loadRequested.Clear();
			_loadAttempts.Clear();
			_loadRequestTime.Clear();
			_lazyLoadCooldown = 0f;
			_pendingConfirmType = 0;
			_selectedIndex = 0;
			_hasSelectedUi = false;
			_rowErrLogged.Clear();
			_activeSetDirty = true;
			_lastRefresh = 0f;
			_lastActiveCount = -1;
		}
		if (UI == null || UI.Root == null)
		{
			if (Time.unscaledTime >= _buildCooldownUntil)
			{
				try
				{
					PanelBuilder.DestroyStrayPanels();
				}
				catch
				{
				}
				if (!BuildUI())
				{
					_buildFailCount++;
					_buildCooldownUntil = Time.unscaledTime + ((_buildFailCount >= 5) ? 30f : 2f);
					if (_buildFailCount == 1 || _buildFailCount % 10 == 0)
					{
						MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] Panel build failed (x" + _buildFailCount + ", reason: " + (string.IsNullOrEmpty(PanelBuilder.LastError) ? "unknown" : PanelBuilder.LastError) + ")");
					}
				}
				else if (Rows.Count > 0)
				{
					_buildFailCount = 0;
				}
			}
			if (UI == null || UI.Root == null)
			{
				return;
			}
		}
		if (Rows.Count == 0 && !PanelBuilder.HasPendingRows)
		{
			if (!(Time.unscaledTime < _buildCooldownUntil))
			{
				_buildFailCount++;
				_buildCooldownUntil = Time.unscaledTime + ((_buildFailCount >= 5) ? 30f : 2f);
				if (_buildFailCount == 1 || _buildFailCount % 10 == 0)
				{
					MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] panel has 0 rows built (build aborted?), rebuilding (x" + _buildFailCount + ").");
				}
				try
				{
					UnityEngine.Object.Destroy(UI.Root);
				}
				catch
				{
				}
				UI = null;
				PanelBuilder.ClearPending();
			}
			return;
		}
		bool galleryOpen = false;
		try
		{
			GalleryConditionUI cond = GetCond();
			if (cond != null && IsCondVisible(cond))
			{
				galleryOpen = true;
			}
		}
		catch
		{
		}
		if (!galleryOpen)
		{
			_suppressAutoShow = false;
		}
		bool shouldShow = PanelVisible || (galleryOpen && !_suppressAutoShow);
		if (!shouldShow)
		{
			if (UI.Root.activeSelf)
			{
				UI.HideAuto();
			}
			bool openKeyPressed = false;
			string openKeySource = null;
			try
			{
				Keyboard cachedKeyboard = GetCachedKeyboard();
				// 同一帧刚关闭过就不再响应开关，防止抖一下又被打开（F9 方便无独立 Home/Delete 的笔记本用户）。
				if (cachedKeyboard != null && ClosedFrame != Time.frameCount && (cachedKeyboard.homeKey.wasPressedThisFrame || cachedKeyboard.deleteKey.wasPressedThisFrame || cachedKeyboard.f9Key.wasPressedThisFrame))
				{
					openKeyPressed = true;
					openKeySource = "Home/Delete/F9";
				}
			}
			catch (Exception ex)
			{
				ReportOpenKeyException("InputSystem", ex);
			}
			if (!openKeyPressed && _legacyInputUsable && ClosedFrame != Time.frameCount)
			{
				try
				{
					if (Application.isFocused && (Input.GetKeyDown(KeyCode.Home) || Input.GetKeyDown(KeyCode.Delete) || Input.GetKeyDown(KeyCode.F9)))
					{
						openKeyPressed = true;
						openKeySource = "Home/Delete/F9 (LegacyFallback)";
					}
				}
				catch
				{
					_legacyInputUsable = false;
					MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Legacy Input API not active in this game; using InputSystem only.");
				}
			}
			if (openKeyPressed)
			{
				PanelVisible = true;
				_suppressAutoShow = false;
				OpenedFrame = Time.frameCount;
				shouldShow = true;
				MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Panel opened by " + openKeySource + ".");
			}
		}
		if (!shouldShow)
		{
			if (UI.Root.activeSelf)
			{
				UI.HideAuto();
			}
			return;
		}
		if (!UI.Root.activeSelf)
		{
			UI.Show();
			RebuildActiveSet();
			RefreshActiveCount(force: true);
			_loadAttempts.Clear();
			// 面板刚打开：上一次留下的「待二次确认」作废。
			// 否则关掉面板隔一阵再打开，那个状态名字还是红的，点一下就直接开了。
			_pendingConfirmType = 0;
		}
		try
		{
			StepLazyLoad();
		}
		catch (Exception ex)
		{
			// 【v1.0.31 修复】同 StepPendingRows：不再空吞。
			ReportHotPathException("StepLazyLoad", ex);
		}
		// 面板开着时定期检查「当前挂着的高危状态」，作为第二道提醒。
		try
		{
			StepSaveRiskNotice();
		}
		catch
		{
		}
		float time = Time.unscaledTime;
		// 游戏侧数据发生变化时才重建激活集合，并定期做 2 秒全量对账防屏外状态滞后。
		if (_activeSetDirty && GetAbnormalList() != null)
		{
			_activeSetDirty = false;
			_lastActiveSyncTime = time;
			RebuildActiveSet();
			RefreshActiveCount(force: true);
		}
		else if (time - _lastActiveSyncTime >= 2f && GetAbnormalList() != null)
		{
			_lastActiveSyncTime = time;
			RebuildActiveSet();
			RefreshActiveCount(force: false);
		}
		// 行刷新节流：有变化时最快 0.05 秒一次，另外 0.5 秒兜底刷新一次。
		if ((UI.RowsDirty && time - _lastRefresh >= 0.05f) || time - _lastRefresh > 0.5f)
		{
			UI.RowsDirty = false;
			_lastRefresh = time;
			RefreshRows();
			RefreshActiveCount(force: false);
		}
	}

	/// <summary>判断图鉴条件 UI 是否真的可见：沿父级链收集 CanvasGroup，任一 alpha 小于 0.01 即视为隐藏。</summary>
	private static bool IsCondVisible(GalleryConditionUI cond)
	{
		if (cond == null)
		{
			return false;
		}
		try
		{
			GameObject condObject = cond.gameObject;
			if (condObject == null || !condObject.activeInHierarchy)
			{
				return false;
			}
		}
		catch
		{
			return false;
		}
		// 只有换成另一个条件 UI 时才重新收集父级 CanvasGroup 链。
		if (_condGroupsOwner != cond)
		{
			_condGroupsOwner = cond;
			_condGroups.Clear();
			try
			{
				Transform node = cond.GetComponent<RectTransform>();
				int depth = 0;
				while (node != null && depth < 32)
				{
					try
					{
						CanvasGroup parentGroup = node.GetComponent<CanvasGroup>();
						if (parentGroup != null)
						{
							_condGroups.Add(parentGroup);
						}
					}
					catch
					{
					}
					node = node.parent;
					depth++;
				}
			}
			catch
			{
			}
		}
		for (int i = 0; i < _condGroups.Count; i++)
		{
			CanvasGroup canvasGroup = _condGroups[i];
			if (canvasGroup == null)
			{
				_condGroupsOwner = null;
				continue;
			}
			try
			{
				// 父级链上任一 CanvasGroup 淡出，即认为图鉴界面没有打开。
				if (canvasGroup.alpha < 0.01f)
				{
					return false;
				}
			}
			catch
			{
			}
		}
		return true;
	}

	/// <summary>调用 PanelBuilder 构建面板并接管返回值；构建异常只记日志，不向外抛出。</summary>
	private static bool BuildUI()
	{
		try
		{
			GameObjectsRef builtUi = PanelBuilder.Build();
			if (builtUi == null || builtUi.Root == null)
			{
				return false;
			}
			UI = builtUi;
			// 置为 -1 以强制下一次刷新计数文本。
			_lastActiveCount = -1;
			// 【v1.0.43】面板刚建出来时，PanelBuilder.Build 会把 CurrentHint 重置成
			// HintDefault / HintCompact（BaseHint 也跟着重置），开关状态后缀「【保留:开】」
			// 就丢了。这里补一次，保证「开着保留 + 中途改分辨率」时提示栏还是对的。
			RefreshCarryHint();
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Mod panel ready.");
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] 就绪：按 Home / Delete / F9 打开或关闭异常状态面板（笔记本用户建议直接按 F9）。");
			return true;
		}
		catch (Exception ex)
		{
			MelonLogger.Error("[AllAbnormalMod][DYJ-CBWP-YD-XL] Panel build exception: " + ex.Message);
			return false;
		}
	}

	/// <summary>
	/// 设置当前选中的行。
	///
	/// 选中高亮是画在行背景色上的，而背景由 RefreshRows 按可视区批量写，
	/// 所以这里直接刷一遍可视区（而不是只刷变化的两行）；
	/// 再单独补刷「刚刚失去选中」的那一行 —— 它可能已经滚出可视区，
	/// 不在上面那轮的范围内，不补的话会留在高亮状态。
	/// </summary>
	internal static void SetSelected(int index)
	{
		if (Rows.Count == 0)
		{
			return;
		}
		index = Mathf.Clamp(index, 0, Rows.Count - 1);
		int previousIndex = _selectedIndex;
		_selectedIndex = index;
		_hasSelectedUi = true;
		RefreshRows();
		if (previousIndex != index)
		{
			RefreshRowAt(previousIndex);
		}
	}

	/// <summary>预生成 “Lv0” 到 “Lvmax” 的文本表，避免每帧拼接字符串。</summary>
	private static string[] BuildLvTextTable(int max)
	{
		string[] table = new string[max + 1];
		for (int i = 0; i <= max; i++)
		{
			table[i] = "Lv" + i;
		}
		return table;
	}

	/// <summary>刷新单行：等级、状态文本、状态名与背景色，只在值发生变化时才写 UI。</summary>
	private static void RefreshRow(int index, AbnormalList list, bool probeData)
	{
		if (index < 0 || index >= Rows.Count)
		{
			return;
		}
		StatusRow statusRow = Rows[index];
		if (statusRow == null)
		{
			return;
		}
		try
		{
			// 一旦被判定为不可用就永久屏蔽（游戏 API 无法设置该状态）。
			bool isBlocked = (statusRow.Blocked = statusRow.Blocked || UnavailableTypes.Contains((int)statusRow.Type));
			// 危险状态：名字要染警示色，其中「已点过一次等确认」的那个还要再红一档。
			bool isRisky = IsRiskyStatus((int)statusRow.Type);
			bool isArmed = isRisky && _pendingConfirmType == (int)statusRow.Type;
			if (statusRow.Data == null && !isBlocked && probeData)
			{
				statusRow.Data = TryGetData(statusRow.Type);
				if (statusRow.Data != null)
				{
					NameCache.Remove((int)statusRow.Type);
					CacheRowName(statusRow);
					statusRow.LastName = null;
					// 数据一到手就顺便判定它的存档风险，把结果记进日志备查。
					JudgeSaveRisk((int)statusRow.Type, statusRow.Data);
				}
			}
			int currentLevel = 0;
			if (statusRow.Data != null)
			{
				if (list != null)
				{
					try
					{
						currentLevel = (statusRow.ModelLv = list.GetAbnormalLevel(statusRow.Type));
						if (currentLevel > 0)
						{
							_activeTypes.Add((int)statusRow.Type);
						}
						else
						{
							_activeTypes.Remove((int)statusRow.Type);
						}
					}
					catch
					{
						currentLevel = ((statusRow.ModelLv >= 0) ? statusRow.ModelLv : 0);
					}
				}
				else
				{
					currentLevel = ((statusRow.ModelLv >= 0) ? statusRow.ModelLv : 0);
				}
			}
			int loadAttempts;
			// 状态码约定：-5 危险待确认 / -4 危险未开 / -3 加载失败 / -2 被屏蔽 /
			//             -1 加载中 / 大于等于 0 表示当前等级。
			int stateCode;
			if (isBlocked)
			{
				stateCode = CodeBlocked;
			}
			else if (statusRow.Data == null)
			{
				stateCode = ((_loadAttempts.TryGetValue((int)statusRow.Type, out loadAttempts) && loadAttempts >= MaxAutoLoadAttempts) ? CodeFailed : CodeLoading);
			}
			else if (isRisky && currentLevel <= 0)
			{
				// 危险状态还没开：状态栏直接显示警示符，比显示 OFF 有用得多。
				stateCode = (isArmed ? CodeRiskyArmed : CodeRisky);
			}
			else
			{
				stateCode = currentLevel;
			}
			if (statusRow.StateText != null && statusRow.LastStateCode != stateCode)
			{
				statusRow.LastStateCode = stateCode;
				string stateLabel;
				Color stateColor;
				if (isBlocked)
				{
					stateLabel = "×";
					stateColor = StateUnavailableColor;
				}
				else
				{
					switch (stateCode)
					{
					case CodeFailed:
						stateLabel = "✗";
						stateColor = StateUnavailableColor;
						break;
					case CodeRisky:
						// 危险状态、还没开：一个感叹号，配上黄色的名字就够醒目了。
						stateLabel = "!";
						stateColor = NameRiskColor;
						break;
					case CodeRiskyArmed:
						// 已经点过一次：两个感叹号 + 红色，意思是「再点一次就真开了」。
						stateLabel = "!!";
						stateColor = NameArmedColor;
						break;
					case CodeLoading:
						stateLabel = "…";
						stateColor = StateLoadingColor;
						break;
					default:
						if (currentLevel <= 0)
						{
							stateLabel = "OFF";
							stateColor = StateOffColor;
						}
						else
						{
							stateLabel = ((currentLevel < LvText.Length) ? LvText[currentLevel] : ("Lv" + currentLevel));
							stateColor = StateOnColor;
						}
						break;
					}
				}
				statusRow.StateText.text = stateLabel;
				statusRow.StateText.color = stateColor;
			}
			// 等级、名称、屏蔽状态或危险状态有变化时才写 UI，减少文本与颜色赋值开销。
			if (currentLevel != statusRow.LastLv || statusRow.LastName == null || statusRow.LastNameBlocked != isBlocked || statusRow.LastRisky != isRisky || statusRow.LastArmed != isArmed)
			{
				statusRow.LastLv = currentLevel;
				if (statusRow.NameText != null)
				{
					string statusName = GetStatusName(statusRow, currentLevel);
					if (statusRow.LastName != statusName || statusRow.LastNameBlocked != isBlocked || statusRow.LastRisky != isRisky || statusRow.LastArmed != isArmed)
					{
						statusRow.LastName = statusName;
						statusRow.LastNameBlocked = isBlocked;
						statusRow.LastRisky = isRisky;
						statusRow.LastArmed = isArmed;
						statusRow.NameText.text = statusName;
						// 危险状态的名字染警示色：黄=有风险，红=已点过一次、再点就生效。
						if (isBlocked)
						{
							statusRow.NameText.color = NameBlockedColor;
						}
						else if (isArmed)
						{
							statusRow.NameText.color = NameArmedColor;
						}
						else if (isRisky)
						{
							statusRow.NameText.color = NameRiskColor;
						}
						else
						{
							statusRow.NameText.color = NameNormalColor;
						}
					}
				}
			}
			// 选中高亮：只有被选中的那一行使用选中底色。
			bool isSelected = _hasSelectedUi && index == _selectedIndex;
			if (statusRow.Bg != null && (statusRow.LastSelected != isSelected || statusRow.LastBgLv != currentLevel))
			{
				statusRow.LastSelected = isSelected;
				statusRow.LastBgLv = currentLevel;
				statusRow.Bg.color = (isSelected ? BgSelectedColor : ((currentLevel > 0) ? BgOnColor : BgOffColor));
			}
		}
		catch (Exception ex)
		{
			LogRowError(index, ex);
		}
	}

	/// <summary>记录行刷新异常；同一下标只记一次，最多打印 5 条。</summary>
	private static void LogRowError(int index, Exception ex)
	{
		if (_rowErrLogged.Add(index) && _rowErrLogged.Count <= 5)
		{
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] row " + index + " refresh failed: " + ex.Message);
		}
	}

	/// <summary>刷新指定下标的行（键盘或鼠标操作后调用）。</summary>
	internal static void RefreshRowAt(int index)
	{
		if (index >= 0 && index < Rows.Count)
		{
			RefreshRow(index, GetAbnormalList(), probeData: true);
		}
	}

	/// <summary>只做行的视觉初始化：不探测数据、不请求加载。</summary>
	internal static void InitRowVisual(int index)
	{
		RefreshRow(index, null, probeData: false);
	}

	/// <summary>刷新当前滚动可视范围内的所有行，屏幕外的行跳过以省性能。</summary>
	private static void RefreshRows()
	{
		if (Rows.Count == 0)
		{
			return;
		}
		AbnormalList abnormalList = GetAbnormalList();
		bool probeData = abnormalList != null;
		int firstIndex = 0;
		int lastIndex = Rows.Count - 1;
		if (UI != null)
		{
			float rowStride = UI.RowH + UI.RowSpacing;
			float viewHeight = UI.ViewHeight;
			// 只刷新可视区上下各多一行的范围，屏幕外的行不动。
			if (rowStride > 0.01f && viewHeight > 1f)
			{
				firstIndex = Mathf.Max(0, Mathf.FloorToInt(UI.ScrollY / rowStride) - 1);
				lastIndex = Mathf.Min(Rows.Count - 1, Mathf.CeilToInt((UI.ScrollY + viewHeight) / rowStride) + 1);
			}
		}
		if (firstIndex > lastIndex)
		{
			firstIndex = lastIndex;
		}
		for (int i = firstIndex; i <= lastIndex; i++)
		{
			RefreshRow(i, abnormalList, probeData);
		}
	}

	/// <summary>解析某等级对应的本地化名称 ID：优先取该等级的名字，取不到则退回整体名称 ID。</summary>
	private static int ResolveNameId(StatusRow row, int level)
	{
		if (level >= 1)
		{
			try
			{
				AbnormalOne abnormalOne = row.Data.GetAbnormalOne(level);
				if (abnormalOne != null)
				{
					return (int)abnormalOne.m_AbnormalNameID;
				}
			}
			catch
			{
			}
		}
		try
		{
			return (int)row.Data.AbnormalNameID;
		}
		catch
		{
		}
		return 0;
	}

	/// <summary>判断一个名字能否作为显示名：非空、不超过 14 字、不含富文本标记与换行。</summary>
	private static bool IsUsableName(string nameText)
	{
		if (string.IsNullOrEmpty(nameText))
		{
			return false;
		}
		if (nameText.Length > 14)
		{
			return false;
		}
		// 名字里出现 "[[" 是富文本标记，不能直接当显示名。
		if (nameText.IndexOf("[[", StringComparison.Ordinal) >= 0)
		{
			return false;
		}
		if (nameText.IndexOf('\n') >= 0)
		{
			return false;
		}
		return true;
	}

	/// <summary>把名称 ID 解析成文本：先查游戏本地化，再退回内置中文名表。</summary>
	private static string ResolveNameText(int nameId)
	{
		if (nameId <= 0)
		{
			return null;
		}
		string localized = null;
		try
		{
			LocalizeManager localize = ManagerList.Localize;
			if (localize != null)
			{
				localized = localize.GetLcText((LocalizeID)nameId);
			}
		}
		catch
		{
		}
		if (!string.IsNullOrEmpty(localized))
		{
			return localized;
		}
		if (ZhNames.Table.TryGetValue(nameId, out var zhName) && IsUsableName(zhName))
		{
			return zhName;
		}
		return null;
	}

	/// <summary>为某一行建立显示名缓存：取能拿到的第一个等级名，兜底使用类型名表。</summary>
	internal static void CacheRowName(StatusRow row)
	{
		if (row == null || row.Data == null)
		{
			return;
		}
		int type = (int)row.Type;
		if (NameCache.ContainsKey(type))
		{
			return;
		}
		string cachedName = null;
		int maxLevel = 1;
		try
		{
			// 等级上限封顶 20，与 LvText 表的长度保持一致。
			maxLevel = Mathf.Clamp(row.Data.MaxLevel, 1, MaxNameScanLevel);
		}
		catch
		{
		}
		for (int i = 1; i <= maxLevel; i++)
		{
			string resolved = ResolveNameText(ResolveNameId(row, i));
			if (!string.IsNullOrEmpty(resolved))
			{
				cachedName = resolved;
				break;
			}
		}
		if (string.IsNullOrEmpty(cachedName))
		{
			cachedName = ResolveNameText(ResolveNameId(row, 0));
		}
		if (string.IsNullOrEmpty(cachedName))
		{
			cachedName = (TypeNames.Table.TryGetValue(type, out var fallbackName) ? fallbackName : null);
		}
		if (!string.IsNullOrEmpty(cachedName))
		{
			NameCache[type] = cachedName;
		}
	}

	/// <summary>取得某行在指定等级下应显示的名称，逐级降级到缓存、名称表与 “#类型ID”。</summary>
	internal static string GetStatusName(StatusRow row, int level)
	{
		if (row == null)
		{
			return "";
		}
		int type = (int)row.Type;
		if (row.Data == null)
		{
			if (!TypeNames.Table.TryGetValue(type, out var tableName))
			{
				return "#" + type;
			}
			return tableName;
		}
		try
		{
			// 游戏对未解锁等级会返回占位名（“状态”开头），低等级时优先使用缓存里的真名。
			if (NameCache.TryGetValue(type, out var cachedShortName) && !string.IsNullOrEmpty(cachedShortName) && !cachedShortName.StartsWith("状态") && level < 2)
			{
				return cachedShortName;
			}
			if (level > 0)
			{
				string levelName = ResolveNameText(ResolveNameId(row, level));
				if (!string.IsNullOrEmpty(levelName))
				{
					return levelName;
				}
			}
			if (NameCache.TryGetValue(type, out var cachedFallbackName) && !string.IsNullOrEmpty(cachedFallbackName))
			{
				return cachedFallbackName;
			}
			string lv1Name = ResolveNameText(ResolveNameId(row, 1));
			if (!string.IsNullOrEmpty(lv1Name))
			{
				return lv1Name;
			}
		}
		catch
		{
		}
		if (TypeNames.Table.TryGetValue(type, out var fallbackTableName))
		{
			return fallbackTableName;
		}
		int typeId = (int)row.Type;
		return "异常 " + typeId;
	}

	/// <summary>安全地取得玩家异常状态列表；管理器不可用时返回 null。</summary>
	internal static AbnormalList GetAbnormalList()
	{
		try
		{
			PlayerStatusManager playerStatus = ManagerList.PlayerStatus;
			if (playerStatus == null)
			{
				return null;
			}
			return playerStatus.AbnormalList;
		}
		catch
		{
			return null;
		}
	}

	/// <summary>重建“已激活状态”集合：遍历全部已知类型查询当前等级。</summary>
	private static void RebuildActiveSet()
	{
		_activeTypes.Clear();
		AbnormalList abnormalList = GetAbnormalList();
		if (abnormalList == null)
		{
			return;
		}
		int[] allTypeValues = AllTypeValues;
		for (int i = 0; i < allTypeValues.Length; i++)
		{
			try
			{
				if (abnormalList.GetAbnormalLevel((AbnormalType)allTypeValues[i]) > 0)
				{
					_activeTypes.Add(allTypeValues[i]);
				}
			}
			catch
			{
			}
		}
	}

	/// <summary>刷新面板上的“已挂:N”计数；未强制且数量未变时直接返回。</summary>
	private static void RefreshActiveCount(bool force)
	{
		if (UI == null || UI.ActiveCountText == null)
		{
			return;
		}
		int count = _activeTypes.Count;
		if (!force && count == _lastActiveCount)
		{
			return;
		}
		_lastActiveCount = count;
		try
		{
			// 注意：这里**不要**再顺手加日志。MelonLogger.Msg 走的是
			// NativeMsg(..., null, txt)，会触发 GetMelonFromStackTrace()
			// 里的 new StackTrace(3, true)（要解析文件名与行号），再加 native 写盘。
			// 而本方法会被 IsLastActiveStatus(force: true) 调用 —— 每关一个状态就打一行。
			// 面板上已经有「已挂:N」了，这里不需要额外留痕。
			UI.ActiveCountText.text = "已挂:" + count;
		}
		catch
		{
		}
	}

	/// <summary>判断当前是否只剩最后一个已激活状态（游戏不允许把列表清空）。</summary>
	private static bool IsLastActiveStatus()
	{
		try
		{
			RebuildActiveSet();
			RefreshActiveCount(force: true);
		}
		catch
		{
		}
		return _activeTypes.Count <= 1;
	}

	/// <summary>拒绝取消最后一个异常状态时的日志与提示。</summary>
	private static void WarnKeepLastStatus()
	{
		MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] refused to remove the last abnormal status (game UI locks up when the list is empty).");
		ShowHintWarning("注意：最后一个异常状态不能取消 —— 清空后游戏的异常状态界面会卡死，只能重启");
	}

	/// <summary>返回加护类状态的互斥对偶（不孕加护与丧失加护），其它类型返回 0。</summary>
	private static int OppositeProtection(int typeId)
	{
		return typeId switch
		{
			ProtectionBarren => ProtectionLoss,
			ProtectionLoss => ProtectionBarren,
			_ => 0, 
		};
	}

	/// <summary>两个加护必须二选一、不能都关时的日志与提示。</summary>
	private static void WarnProtectionPair()
	{
		MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] refused to remove the last protection buff (barren/loss must keep exactly one).");
		ShowHintWarning("不孕的加护 / 丧失加护 是二选一的：想换直接点另一个，不能两个都关");
	}

	/// <summary>加护互换失败后恢复被移除的那个加护；恢复也失败时提示用户重试。</summary>
	private static void RestoreProtection(AbnormalList list, int typeId, int level)
	{
		if (list == null || typeId == 0 || level <= 0)
		{
			return;
		}
		try
		{
			list.AddAbnormal((AbnormalType)typeId, level);
			_activeTypes.Add(typeId);
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] protection pair: restored type " + typeId + " (Lv" + level + ") after a failed swap.");
		}
		catch (Exception ex)
		{
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] protection pair: restore FAILED for type " + typeId + " (Lv" + level + "), msg=" + ex.Message);
			ShowHintWarning("加护互换没成功，请再点一次那个加护");
		}
	}

	/// <summary>
	/// 取一个 IL2CPP 对象的原生类名（例如 "AbnormalSlipDamage"）。
	/// 为什么不直接用 C# 的 GetType().Name：这游戏是 IL2CPP 编译的，真正的类型信息
	/// 在原生那一侧；直接问原生运行时拿到的名字才和游戏源码里的类名完全一致。
	/// </summary>
	private static string NativeClassName(Il2CppObjectBase obj)
	{
		if (obj == null)
		{
			return null;
		}
		try
		{
			IntPtr klass = IL2CPP.il2cpp_object_get_class(obj.Pointer);
			if (klass == IntPtr.Zero)
			{
				return null;
			}
			IntPtr namePtr = IL2CPP.il2cpp_class_get_name(klass);
			return (namePtr == IntPtr.Zero) ? null : Marshal.PtrToStringAnsi(namePtr);
		}
		catch
		{
			return null;
		}
	}

	/// <summary>
	/// 现场判定：把一个异常状态写进存档，下次读档会不会崩。
	/// 返回 null 表示没发现问题；否则返回一句能直接给玩家看的原因。
	///
	/// 这个判定是「问游戏自己」而不是查表：游戏给每个状态挂的扩展组件就是它的行为，
	/// 含 SlipDamage / GameEnd / AutoDead 的都进不了存档，一看一个准，也不会随版本失效。
	/// </summary>
	private static string DetectSaveRisk(AbnormalData data)
	{
		if (data == null)
		{
			return null;
		}
		try
		{
			Il2CppReferenceArray<AbnormalExtension> extensions = data.m_AbnormalExtensionArray;
			if (extensions == null)
			{
				return null;
			}
			for (int i = 0; i < extensions.Length; i++)
			{
				AbnormalExtension extension = extensions[i];
				if (extension == null)
				{
					continue;
				}
				string className = NativeClassName(extension);
				if (string.IsNullOrEmpty(className))
				{
					continue;
				}
				if (className.Contains("SlipDamage"))
				{
					return "持续伤害类，写进存档后读档会崩溃";
				}
				if (className.Contains("GameEnd"))
				{
					return "游戏结束演出类，写进存档后读档会卡住";
				}
				if (className.Contains("AutoDead"))
				{
					return "自动死亡判定类，写进存档后读档会卡住";
				}
			}
		}
		catch
		{
		}
		return null;
	}

	/// <summary>
	/// 判定并记下一个状态的风险，结果缓存起来（每种状态只判定一次）。
	///
	/// 只有**判定出风险**的才写日志（实测 70 个里只有 4 个）。
	/// 早先是每个状态都写一行，但 70 行里 66 行是 "safe"，信息密度太低，
	/// 而每行都要付一次栈回溯 + native 写盘 —— 不值当。
	/// 安全的那些看 RiskyStatuses 名单与 DetectSaveRisk 的判据即可。
	/// </summary>
	private static string JudgeSaveRisk(int typeId, AbnormalData data)
	{
		if (SaveRisks.TryGetValue(typeId, out string cached))
		{
			return cached;
		}
		if (data == null)
		{
			return null;
		}
		string risk = DetectSaveRisk(data);
		SaveRisks[typeId] = risk;
		if (risk != null)
		{
			MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] save-risk: " + GetDisplayName(typeId) + " (" + typeId + ") -> " + risk);
		}
		return risk;
	}

	/// <summary>查一个状态已知的风险（不触发新判定）。判定过就用判定结果，否则退回兜底名单。</summary>
	private static string KnownSaveRisk(int typeId)
	{
		// 运行时判定优先 —— 它看的是游戏真正挂上去的扩展组件，最准。
		if (SaveRisks.TryGetValue(typeId, out string judged) && judged != null)
		{
			return judged;
		}
		// 判定不到（例如没加载到数据），或判定为安全但属于「API 层面危险」的，退回静态名单。
		return RiskyStatuses.TryGetValue(typeId, out string known) ? known : null;
	}

	/// <summary>统一判定某状态是否有风险（覆盖静态 7 项名单与运行时 DetectSaveRisk 现场判出）。</summary>
	private static bool IsRiskyStatus(int typeId)
	{
		return KnownSaveRisk(typeId) != null;
	}

	/// <summary>
	/// 取一个状态在面板上显示的名字 —— 必须与行内显示完全一致。
	///
	/// 为什么不直接用 TypeNames.Table：那张表只是**最后一层兜底**。
	/// 行内的名字走 GetStatusName，它会先问游戏本地化，取不到才轮到表；
	/// 而警告文案若直接取表，同一个状态就会出现
	/// 「面板上叫黑暗、提示里写束缚」这种两个名字的情况，玩家会以为是两回事。
	/// </summary>
	private static string GetDisplayName(int typeId)
	{
		// NameCache 由 CacheRowName 填好，装的正是行内显示用的那个名字。
		if (NameCache.TryGetValue(typeId, out string cached) && !string.IsNullOrEmpty(cached))
		{
			return cached;
		}
		// 缓存还没建（这一行还没刷新过）：按 typeId 找到那一行，走同一套解析。
		for (int i = 0; i < Rows.Count; i++)
		{
			StatusRow row = Rows[i];
			if (row == null || (int)row.Type != typeId)
			{
				continue;
			}
			try
			{
				string resolved = GetStatusName(row, 0);
				if (!string.IsNullOrEmpty(resolved))
				{
					return resolved;
				}
			}
			catch
			{
			}
			break;
		}
		// 实在拿不到（行还没建）才退回类型名表。
		return TypeNames.Table.TryGetValue(typeId, out string fallback) ? fallback : ("ID " + typeId);
	}

	/// <summary>危险状态第一次被点：只给黄色警告，什么都不做。</summary>
	private static void WarnRiskyFirstClick(int typeId)
	{
		string name = GetDisplayName(typeId);
		string reason = KnownSaveRisk(typeId) ?? "有风险";
		MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] risky status first click: " + name + " (" + typeId + ") - " + reason + "; not applied, needs a second click.");
		ShowHintWarning("⚠ " + name + "：" + reason + "。这个状态可能会导致坏档，建议测试之前先存档 —— 再点一次才会真正开启");
	}

	/// <summary>危险状态第二次被点：转成红色警告，然后放行。</summary>
	private static void WarnRiskySecondClick(int typeId)
	{
		string name = GetDisplayName(typeId);
		MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] risky status confirmed by second click: " + name + " (" + typeId + "); applying now.");
		ShowHintWarning("⚠ 已确认开启「" + name + "」：如果游戏卡住、黑屏或读档失败，请直接重启游戏", armed: true);
	}

	/// <summary>拼文本、把提示栏点亮成警告色，并写一条 Warning 日志。</summary>
	private static void ShowSaveRiskWarning(int typeId, string risk)
	{
		string name = GetDisplayName(typeId);
		MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] SAVE RISK: " + name + " (" + typeId + ") - " + risk + ". Applied anyway; warning only.");
		ShowHintWarning("⚠ " + name + "：" + risk + "，存档可能作废（已照常开启，请谨慎存档）");
	}

	/// <summary>
	/// 玩家刚把一个状态打开时调用：若是高危状态就警告一句。
	/// 只警告、不阻止 —— 面板照常把它挂上。
	/// </summary>
	private static void WarnSaveRiskOnApply(StatusRow row, int typeId)
	{
		try
		{
			string risk = KnownSaveRisk(typeId);
			if (risk == null && row != null)
			{
				risk = JudgeSaveRisk(typeId, row.Data);
			}
			if (risk == null || !RiskWarned.Add(typeId))
			{
				return;
			}
			ShowSaveRiskWarning(typeId, risk);
		}
		catch
		{
		}
	}

	/// <summary>
	/// 第二道保险：面板开着的时候每秒扫一次「当前已挂的状态」。
	/// 这样即使高危状态是读档时自带的（不是这次点开的），玩家也能看到警告。
	/// </summary>
	private static void StepSaveRiskNotice()
	{
		if (Time.unscaledTime < _riskNoticeCooldown)
		{
			return;
		}
		_riskNoticeCooldown = Time.unscaledTime + 1f;
		if (_activeTypes.Count == 0)
		{
			return;
		}
		foreach (int typeId in _activeTypes)
		{
			string risk = KnownSaveRisk(typeId);
			if (risk == null || !RiskWarned.Add(typeId))
			{
				continue;
			}
			ShowSaveRiskWarning(typeId, risk);
			// 一次只提醒一个，免得连续覆盖提示栏。
			return;
		}
	}

	/// <summary>在面板提示栏显示 6 秒警告文本，到时间由 RestoreHint 还原。</summary>
	private static void ShowHintWarning(string message)
	{
		ShowHintWarning(message, armed: false);
	}

	/// <summary>同上，但可以选更重的红色（armed=true）—— 用在「即将真正生效」那一步。</summary>
	private static void ShowHintWarning(string message, bool armed)
	{
		// 6 秒后由 Tick 调用 RestoreHint 还原提示栏。
		_hintWarnUntil = Time.unscaledTime + HintWarnSeconds;
		try
		{
			if (UI != null && UI.HintText != null)
			{
				UI.HintText.text = message;
				UI.HintText.color = (armed ? PanelBuilder.HintErrorColor : PanelBuilder.HintWarnColor);
			}
		}
		catch
		{
		}
	}

	/// <summary>把提示栏还原成默认的操作说明。</summary>
	private static void RestoreHint()
	{
		_hintWarnUntil = 0f;
		try
		{
			if (UI != null && UI.HintText != null)
			{
				// 文案由 PanelBuilder 按当前布局给（紧凑布局只有一行可用），
				// 不在这里写死 —— 否则低分辨率下面板会塞进一段放不下的长文案。
				UI.HintText.text = PanelBuilder.CurrentHint;
				UI.HintText.color = PanelBuilder.HintColor;
			}
		}
		catch
		{
		}
	}

	/// <summary>核心操作：把某行设为目标等级，处理加护互斥、最后一个状态保护与失败回滚。</summary>
	internal static void ApplyLevel(StatusRow row, int newLevel)
	{
		if (row == null)
		{
			return;
		}
		int type = (int)row.Type;
		if (row.Blocked || UnavailableTypes.Contains(type))
		{
			row.Blocked = true;
			// 点击被屏蔽的行只提示一次，避免刷日志。
			if (!_loggedBlockedClick)
			{
				_loggedBlockedClick = true;
				MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Clicked a blocked status: type " + type + " (ignored, no game API call)");
			}
			return;
		}
		if (row.Data == null)
		{
			// 正常情况下走不到这里 —— 两个调用点（ToggleRow / AdjustRowLevel）都在
			// Data == null 时提前 return 了，真正的手动重试在 RetryIfGaveUp 里做。
			// 保留这段是防御：万一以后有人直接调 ApplyLevel，至少不会对空数据下手。
			RetryIfGaveUp(row);
			EnsureTypeLoaded(row.Type);
			return;
		}
		AbnormalList abnormalList = GetAbnormalList();
		if (abnormalList == null)
		{
			return;
		}
		int maxLevel = 1;
		try
		{
			maxLevel = Mathf.Max(1, row.Data.MaxLevel);
		}
		catch
		{
		}
		int targetLevel = Mathf.Clamp(newLevel, 0, maxLevel);
		int currentLevel = 0;
		try
		{
			currentLevel = abnormalList.GetAbnormalLevel(row.Type);
		}
		catch
		{
		}
		if (currentLevel == targetLevel)
		{
			return;
		}
		// 危险状态开之前必须点两次：第一次只弹警告、不生效；第二次转红后才真正挂上。
		//
		// 为什么必须带 currentLevel <= 0：这里拦的是「从关到开」那一步。
		// 已经开着的危险状态再按 A/D 调等级时如果也拦，就变成升一级要点两下
		// （A/D 还支持长按连发），既烦又没意义 —— 风险在开启那一刻就已经承担了。
		// 关闭（targetLevel <= 0）同样不受影响，照常一下关掉。
		bool confirmedRisky = false;
		if (currentLevel <= 0 && targetLevel > 0 && IsRiskyStatus(type))
		{
			if (_pendingConfirmType != type)
			{
				_pendingConfirmType = type;
				WarnRiskyFirstClick(type);
				RefreshRows();
				return;
			}
			_pendingConfirmType = 0;
			confirmedRisky = true;
			// 这里不 return —— 先完成实际校验与开启，成功后再弹出红色确认提示。
		}
		else if (_pendingConfirmType != 0)
		{
			// 玩家改点了别的状态：撤销上一次的待确认，免得过一会儿手滑点到就开了。
			_pendingConfirmType = 0;
			RefreshRows();
		}
		int oppositeType = OppositeProtection(type);
		int removedOppositeLevel = 0;
		// 加护是二选一的：设置新加护前先移除旧的那个，失败时回滚。
		if (oppositeType != 0)
		{
			int oppositeLevel = 0;
			try
			{
				oppositeLevel = abnormalList.GetAbnormalLevel((AbnormalType)oppositeType);
			}
			catch
			{
			}
			if (targetLevel <= 0)
			{
				if (oppositeLevel <= 0)
				{
					WarnProtectionPair();
					return;
				}
			}
			else if (oppositeLevel > 0)
			{
				int oppositeLeft = -1;
				try
				{
					abnormalList.RemoveAbnormal((AbnormalType)oppositeType);
					oppositeLeft = abnormalList.GetAbnormalLevel((AbnormalType)oppositeType);
				}
				catch (Exception ex)
				{
					MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] protection pair swap failed: type " + oppositeType + ", msg=" + ex.Message);
					ShowHintWarning("「" + GetDisplayName((int)row.Type) + "」需要先移除护符互斥的另一项，但移除失败，本次未切换。");
					return;
				}
				// 严格校验 == 0 才算移除成功（-1 读取异常与 > 0 未归零一律拦截）。
				if (oppositeLeft != 0)
				{
					MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] protection pair: opposite type " + oppositeType + " check returned level " + oppositeLeft + " after RemoveAbnormal; aborting swap.");
					ShowHintWarning("「" + GetDisplayName((int)row.Type) + "」与当前护符互斥，但旧的那项没能移除（当前值 " + oppositeLeft + "），本次未切换。请再点一次试试。");
					return;
				}
				_activeTypes.Remove(oppositeType);
				removedOppositeLevel = oppositeLevel;
				MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] protection pair: swapped " + oppositeType + " -> " + type + ".");
			}
		}
		// 游戏在异常状态列表为空时会卡死，因此禁止取消最后一个状态。
		if (targetLevel <= 0 && currentLevel > 0 && IsLastActiveStatus())
		{
			WarnKeepLastStatus();
			return;
		}
		if (targetLevel > 0)
		{
			bool hasLevelData = false;
			bool probeFailed = false;
			try
			{
				// 目标等级没有对应数据，说明该状态无法通过 API 设置。
				hasLevelData = row.Data.GetAbnormalOne(targetLevel) != null;
			}
			catch
			{
				probeFailed = true;
			}
			if (probeFailed)
			{
				RestoreProtection(abnormalList, oppositeType, removedOppositeLevel);
				return;
			}
			if (!hasLevelData)
			{
				if (currentLevel <= 0)
				{
					MarkUnavailable(row);
				}
				else
				{
					MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] level " + targetLevel + " has no data for type " + type + " (currently Lv" + currentLevel + "), not blocking.");
				}
				RestoreProtection(abnormalList, oppositeType, removedOppositeLevel);
				return;
			}
		}
		int actualLevel = -1;
		try
		{
			if (targetLevel <= 0)
			{
				if (currentLevel > 0)
				{
					abnormalList.RemoveAbnormal(row.Type);
				}
			}
			else if (targetLevel < currentLevel)
			{
				// 降级必须走游戏的 DownAbnormal，不能拿 AddAbnormal 传一个更小的等级。
				int steps = currentLevel - targetLevel;
				for (int i = 0; i < steps; i++)
				{
					abnormalList.DownAbnormal(row.Type);
				}
			}
			else
			{
				abnormalList.AddAbnormal(row.Type, targetLevel);
			}
			try
			{
				actualLevel = abnormalList.GetAbnormalLevel(row.Type);
			}
			catch
			{
				actualLevel = -1;
			}
		}
		catch (Exception setError)
		{
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] set abnormal failed: type " + type + ", current=" + currentLevel + ", want=" + targetLevel + ", msg=" + setError.Message);
			try
			{
				if (currentLevel > 0)
				{
					abnormalList.AddAbnormal(row.Type, currentLevel);
				}
				else
				{
					abnormalList.RemoveAbnormal(row.Type);
				}
			}
			catch
			{
			}
			RestoreProtection(abnormalList, oppositeType, removedOppositeLevel);
			RebuildActiveSet();
			RefreshActiveCount(force: false);
			if (currentLevel > 0)
			{
				MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] level change failed for type " + type + " (" + currentLevel + " -> " + targetLevel + "), left unchanged");
			}
			else
			{
				MarkUnavailable(row);
			}
			try
			{
				RefreshRows();
				return;
			}
			catch
			{
				return;
			}
		}
		if (targetLevel > 0 && currentLevel == 0 && actualLevel == 0)
		{
			RestoreProtection(abnormalList, oppositeType, removedOppositeLevel);
			_activeTypes.Remove(type);
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] set abnormal had no effect: type " + type + " remained Lv0 after AddAbnormal(" + targetLevel + ").");
			ShowHintWarning("「" + GetDisplayName(type) + "」未能生效，请检查状态详情或稍后再试");
			RefreshActiveCount(force: false);
			try { RefreshRows(); } catch { }
			return;
		}
		if (targetLevel < currentLevel && actualLevel >= 0 && actualLevel != targetLevel)
		{
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] level change did not take effect: type " + type + " wanted Lv" + targetLevel + " but is Lv" + actualLevel);
		}
		if (targetLevel <= 0 && actualLevel > 0)
		{
			MelonLogger.Warning("[AllAbnormalMod][DYJ-CBWP-YD-XL] remove abnormal had no effect: type " + type + " remained Lv" + actualLevel);
		}
		bool isNowActive = (actualLevel >= 0) ? (actualLevel > 0) : (targetLevel > 0);
		if (isNowActive)
		{
			_activeTypes.Add(type);
			if (confirmedRisky)
			{
				WarnRiskySecondClick(type);
				RiskWarned.Add(type);
			}
			else
			{
				// 刚把这个状态打开：如果是会弄坏存档的那类，立刻提醒（只提醒，不阻止）。
				WarnSaveRiskOnApply(row, type);
			}
		}
		else
		{
			_activeTypes.Remove(type);
		}
		RefreshActiveCount(force: false);
		try
		{
			RefreshRows();
		}
		catch
		{
		}
	}

	/// <summary>点击切换：当前等级大于 0 就关掉，否则设为 1 级。</summary>
	internal static void ToggleRow(StatusRow row)
	{
		if (row == null)
		{
			return;
		}
		int typeId = (int)row.Type;
		if (row.Blocked || UnavailableTypes.Contains(typeId))
		{
			row.Blocked = true;
			if (!_loggedBlockedClick)
			{
				_loggedBlockedClick = true;
				MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Clicked a blocked status: type " + typeId + " (ignored, no game API call)");
			}
			ShowHintWarning("该状态无法通过游戏接口设置（已屏蔽），详见 Mods\\AllAbnormalMod_blocked.txt");
			return;
		}
		// 数据尚未加载：先发起按需加载，本次点击不处理。
		if (row.Data == null)
		{
			// 已放弃重试（显示 ✗）的，这一下点击就等于「再给我一次机会」：
			// RetryIfGaveUp 会清零计数并弹提示；否则只是再发一次请求、弹「还在加载」。
			bool retried = RetryIfGaveUp(row);
			EnsureTypeLoaded(row.Type);
			// 光 return 的话屏幕上毫无反馈，玩家会以为点了没反应 / 功能坏了。
			if (!retried)
			{
				ShowHintWarning(LoadingHintFor((int)row.Type));
			}
			return;
		}
		int currentLevel = 0;
		try
		{
			AbnormalList abnormalList = GetAbnormalList();
			if (abnormalList != null)
			{
				currentLevel = abnormalList.GetAbnormalLevel(row.Type);
			}
		}
		catch
		{
		}
		ApplyLevel(row, (currentLevel <= 0) ? 1 : 0);
	}

	/// <summary>
	/// 数据还没到手、玩家又点了一次：如果自动重试已经放弃（状态栏显示 ✗），
	/// 就把重试计数清零、重新发一次请求，让这一行有机会自己好起来。
	///
	/// 为什么单独抽成方法、而不是写在 ApplyLevel 里：
	/// ApplyLevel 的两个调用点（ToggleRow / AdjustRowLevel）都在 Data == null 时
	/// 提前 return 了，根本走不到那里 —— 写在那儿是死代码（v1.0.29 就是这么错的）。
	///
	/// 返回 true 表示这次确实做了「放弃后重置」；调用方据此决定还要不要弹
	/// LoadingHintFor 的提示（本方法已经弹过一条更具体的了，再弹会把它盖掉）。
	/// </summary>
	private static bool RetryIfGaveUp(StatusRow row)
	{
		if (row == null)
		{
			return false;
		}
		int type = (int)row.Type;
		if (!_loadAttempts.TryGetValue(type, out int failures) || failures < MaxAutoLoadAttempts)
		{
			return false;
		}
		// 清零重试计数，把这一行从 ✗ 拉回 …，然后重新发一次请求。
		_loadAttempts.Remove(type);
		_loadRequested.Remove(type);
		_loadRequestTime.Remove(type);
		RefreshRows();
		ShowHintWarning("「" + GetDisplayName(type) + "」的数据没加载出来，已重新尝试，等一两秒看看");
		MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] manual reload requested for type " + type + " after " + failures + " auto attempts.");
		return true;
	}

	/// <summary>
	/// 数据还没到手时给玩家的提示。
	///
	/// 要分两种情况，不能一句话打发：
	///   · 正在加载 —— 再等一两秒就好；
	///   · 已经放弃重试（状态栏显示 ✗）—— 再怎么等也不会自己好，
	///     得关掉面板再打开才会重置重试次数。
	/// 只说「还在加载」的话，第二种情况的玩家会一直等下去。
	/// </summary>
	private static string LoadingHintFor(int type)
	{
		bool gaveUp = _loadAttempts.TryGetValue(type, out int attempts) && attempts >= MaxAutoLoadAttempts;
		return gaveUp
			? "这个状态加载不出来了，关掉面板再打开会重新尝试"
			: "这个状态还在加载数据，稍等一下再按一次";
	}

	/// <summary>按方向增减等级（dir 为 +1 或 -1），结果夹在 0 与最大等级之间。</summary>
	internal static void AdjustRowLevel(StatusRow row, int dir)
	{
		if (row == null)
		{
			return;
		}
		int typeId = (int)row.Type;
		if (row.Blocked || UnavailableTypes.Contains(typeId))
		{
			row.Blocked = true;
			if (!_loggedBlockedClick)
			{
				_loggedBlockedClick = true;
				MelonLogger.Msg("[AllAbnormalMod][DYJ-CBWP-YD-XL] Clicked a blocked status: type " + typeId + " (ignored, no game API call)");
			}
			ShowHintWarning("该状态无法通过游戏接口设置（已屏蔽），详见 Mods\\AllAbnormalMod_blocked.txt");
			return;
		}
		if (row.Data == null)
		{
			// 同 ToggleRow：已放弃重试的行，按 A/D 也是一次手动重试。
			bool retried = RetryIfGaveUp(row);
			EnsureTypeLoaded(row.Type);
			if (!retried)
			{
				ShowHintWarning(LoadingHintFor((int)row.Type));
			}
			return;
		}
		int maxLevel = 1;
		int currentLevel = 0;
		try
		{
			maxLevel = Mathf.Max(1, row.Data.MaxLevel);
		}
		catch
		{
		}
		try
		{
			AbnormalList abnormalList = GetAbnormalList();
			if (abnormalList != null)
			{
				currentLevel = abnormalList.GetAbnormalLevel(row.Type);
			}
		}
		catch
		{
		}
		ApplyLevel(row, Mathf.Clamp(currentLevel + dir, 0, maxLevel));
	}

	/// <summary>每帧最多发起一次按需加载：只处理可视区附近且尚未取得数据的行。</summary>
	private static void StepLazyLoad()
	{
		if (Time.unscaledTime < _lazyLoadCooldown || UI == null || Rows.Count == 0)
		{
			return;
		}
		float rowStride = UI.RowH + UI.RowSpacing;
		if (rowStride <= 0.01f)
		{
			return;
		}
		// 只对可视区附近的行发起加载，避免一次性加载全部 70 个类型。
		int firstVisible = Mathf.Max(0, Mathf.FloorToInt(UI.ScrollY / rowStride) - 1);
		int lastVisible = Mathf.Min(Rows.Count - 1, Mathf.CeilToInt((UI.ScrollY + UI.ViewHeight) / rowStride) + 1);
		for (int i = firstVisible; i <= lastVisible; i++)
		{
			StatusRow statusRow = Rows[i];
			if (statusRow == null || statusRow.Data != null || statusRow.Blocked)
			{
				continue;
			}
			int type = (int)statusRow.Type;
			if (UnavailableTypes.Contains(type))
			{
				continue;
			}
			if (_loadRequested.Contains(type))
			{
				// 超过 LoadWaitTimeout 仍未完成，视为请求丢失。
				if (_loadRequestTime.TryGetValue(type, out var requestTime) && !(Time.unscaledTime - requestTime > LoadWaitTimeout))
				{
					continue;
				}
				_loadRequested.Remove(type);
				_loadRequestTime.Remove(type);
				// 超时之后先确认数据是不是其实已经到位了 —— 游戏那边可能已经加载完，
				// 只是我们没收到通知。到了就直接放过，不算一次失败；否则才记失败。
				// （旧写法不看数据，超时即 +1，慢一点的机器容易在 16 秒内把次数耗光。）
				AbnormalData arrived = TryGetData(statusRow.Type);
				if (arrived != null)
				{
					// 数据其实已经到位了：直接挂回这一行，别让它等到下一轮 RefreshRows。
					// 只 continue 不赋值的话，_loadRequested 已经移除，下一帧会再发一次请求
					// —— 白白多跑一趟，而且可能把已经到手的数据又判成「没到」。
					statusRow.Data = arrived;
					NameCache.Remove(type);
					CacheRowName(statusRow);
					statusRow.LastName = null;
					JudgeSaveRisk(type, arrived);
					if (UI != null)
					{
						UI.RowsDirty = true;
					}
					continue;
				}
				_loadAttempts.TryGetValue(type, out var timedOut);
				_loadAttempts[type] = timedOut + 1;
				if (timedOut + 1 >= MaxAutoLoadAttempts)
				{
					continue;
				}
			}
			else
			{
				_loadAttempts.TryGetValue(type, out var attempts);
				// 每种类型最多自动尝试这么多次，超过就不再重试（避免对着一个加载不了的类型反复发请求）。
				// 玩家点一下那一行会清零重试计数（见 ApplyLevel），所以「放弃」不是永久的。
				if (attempts >= MaxAutoLoadAttempts)
				{
					continue;
				}
			}
			if (!EnsureTypeLoaded(statusRow.Type))
			{
				_lazyLoadCooldown = Time.unscaledTime + 1f;
			}
			else
			{
				_lazyLoadCooldown = Time.unscaledTime + 0.15f;
			}
			// 每帧最多发起一次加载请求，避免卡顿。
			break;
		}
	}
}
