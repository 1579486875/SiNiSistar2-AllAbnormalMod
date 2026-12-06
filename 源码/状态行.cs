using Il2CppSiNiSistar2.Obj;
using UnityEngine.UI;

namespace AllAbnormalMod;

/// <summary>
/// 面板里的一行状态：把「游戏侧的类型 + 数据」和「我们自己建的三个 UI 组件」绑在一起。
///
/// 为什么要有这个类：面板是运行时自建的，没有现成的数据源可绑。
/// 每行需要记住 Type（用来调游戏 API）、Data（拿名字和最大等级）、
/// 以及 NameText / StateText / Bg 三个我们自己 new 出来的组件指针 ——
/// 每次刷新都要用它们改文字和底色，现查会变成每帧遍历几十个 Transform。
///
/// 字段全是 public 的（不是属性）：这是纯数据容器，没有校验逻辑，
/// 加属性只会让 70 行的读写多绕一层，没有收益。
/// </summary>
public class StatusRow
{
	internal const string RowTag = "DYJ-CBWP-YD-XL/汐蓝";

	public AbnormalType Type;

	public AbnormalData Data;

	public Text NameText;

	public Text StateText;

	public Image Bg;

	public string LastName;

	public bool LastNameBlocked;

	public int LastStateCode = int.MinValue;

	public int ModelLv = -1;

	public int LastLv = -1;

	public int LastBgLv = -1;

	public bool LastSelected;

	public bool Blocked;

	/// <summary>上一次刷新时这一行是不是「危险状态」，用来决定名字要不要染成警示色。</summary>
	public bool LastRisky;

	/// <summary>上一次刷新时这一行是不是「已点过一次、等第二次确认」。</summary>
	public bool LastArmed;
}
