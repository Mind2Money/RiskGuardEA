//+------------------------------------------------------------------+
//|                                                    RiskGuard.mq5  |
//|                     辅助风控 EA / Auxiliary Risk-Guard Expert     |
//|                                                          RedSTAR  |
//+------------------------------------------------------------------+
//  用途 / Purpose
//  ---------------------------------------------------------------
//  独立的“看门狗”EA：监控整个【账户净值(equity)】，当达到
//  日损 / 总损 / 净值盈利目标 其一时：
//    1) 先平掉【账户全部持仓】(可选同时删除全部挂单)；
//    2) 确认已平干净后，按设置决定是否“停止所有EA交易”
//       (切换终端顶部的“算法交易/AutoTrading”总开关)。
//
//  计算口径 / Measurement (prop-firm 风格, 由需求确认)
//  ---------------------------------------------------------------
//    * 全部阈值均为【起始余额(StartBalance)】的百分比。
//    * 日损   : 触发条件  (日起始净值 - 当前净值) >= 日损% × 起始余额
//               基线 = 当日开始时记录的净值(每个服务器日切换重置)。
//    * 总损   : 触发条件  (起始余额   - 当前净值) >= 总损% × 起始余额
//    * 盈利目标: 触发条件 (当前净值   - 起始余额) >= 盈利% × 起始余额
//    * 任一阈值填 0 = 该项【禁用】(可单独启用需要的检查)。
//
//  关键设计 / Key decisions
//  ---------------------------------------------------------------
//   - 平仓顺序: 必须“先平仓 → 确认 0 持仓 → 再切总开关”。一旦总开关
//     被关闭, EA 将无法再发送任何交易请求(包括平仓), 因此若平仓未完成
//     绝不切换开关, 而是持续重试并告警。getting-flat 优先于 kill-switch。
//   - 切换“算法交易”总开关是异步的(PostMessage), 故在 OnTimer 中延时
//     校验 TERMINAL_TRADE_ALLOWED 是否真的翻转; 失败仅告警(要求人工处理),
//     不自动重投——避免“延迟生效后又被重投翻回 ON”的隐性灾难。
//   - 触发latch(闩锁): 平仓会把浮亏“实现”为余额损失, 之后净值条件仍然成立,
//     若不latch将每tick重复触发。故:
//       * 日损latch  : 每个服务器日切换时清除(每日只触发一次)。
//       * 总损/盈利latch: 永久保留, 直到手动 InpResetState 重置。
//     => 仅平仓(不停EA)时, 日损每天仅触发一次。
//   - 停止开关按触发类型【独立】: InpStopOnLoss 控制回撤(日损/总损)是否停EA,
//     InpStopOnProfit 控制盈利目标是否停EA。典型用法: 回撤只平仓让策略继续跑,
//     到达盈利目标才真正停止所有EA交易。
//   - 所有持久化状态(起始余额/日基线/各latch)写入 GlobalVariable, 并以
//     账户登录号做命名空间(前缀 RG_<login>_), 不同账户互不污染。
//   - 跨EA协作: 触发停止时另设全局标志 GlobalVariable("RG_STOP_ALL")=1,
//     支持其它EA自行检查该标志后自停。该标志由 InpResetState=true 清除。
//
//  使用前提 / Requirements
//  ---------------------------------------------------------------
//   - 若要使用“停止所有EA交易”(切换总开关), 附加EA时需勾选
//     “允许DLL导入(Allow DLL imports)”。未勾选时 EA 仍可运行, 但只会
//     设置 RG_STOP_ALL 标志并告警, 无法自动关闭总开关。
//
//  ⚠ 编译说明 / Build note
//  ---------------------------------------------------------------
//   本文件未在本环境编译/回测(无 MetaEditor)。请在 MetaEditor 中编译,
//   并在【模拟账户】上充分测试后再用于实盘。
//+------------------------------------------------------------------+
#property copyright   "RedSTAR"
#property version     "1.00"
#property description "辅助风控EA：监控整个账户净值，触发日损/总损/盈利目标时平掉全部持仓并可一键停止所有EA交易"

#include <Trade/Trade.mqh>

//================= 输入参数 / Inputs =================================
input double InpStartBalance      = 5000;     // 起始余额 (0=自动取当前余额并记忆)
input double InpDailyLossPct      = 4;     // 日损限制 %  (占起始余额; 0=禁用)
input double InpTotalLossPct      = 10;     // 总损限制 %  (占起始余额; 0=禁用)
input double InpProfitPct         = 5.5;     // 净值盈利目标 % (占起始余额; 0=禁用)
input bool   InpStopOnLoss        = false;   // 回撤(日损/总损)触发后是否“停止所有EA交易”
input bool   InpStopOnProfit      = true;    // 盈利目标触发后是否“停止所有EA交易”
input bool   InpEnableKillSwitch  = true;    // 允许切换“算法交易”总开关 (需允许DLL)
input bool   InpDeletePendings    = true;    // 触发平仓时同时删除账户全部挂单
input int    InpSlippage          = 20;      // 平仓滑点(点)
input int    InpCloseRetries      = 5;       // 平仓重试次数(单tick内)
input bool   InpResetState        = false;   // 重置记忆状态(用后请改回 false)
input bool   InpShowPanel         = true;    // 显示信息面板

//--- Server酱 微信推送 (需在 工具>选项>EA交易 里把对应域名加入WebRequest白名单)
input bool   InpEnableServerChan  = false;             // 启用 Server酱 推送
input string InpServerChanMode    = "turbo";           // turbo = sctapi.ftqq.com; sc3 = <UID>.push.ft07.com
input string InpSendKey           = "PUT_YOUR_SENDKEY_HERE"; // Server酱 SENDKEY
input string InpServerChanUID     = "";                // 仅 sc3 模式需要 (UID)
input int    InpHttpTimeoutMs     = 5000;              // WebRequest 超时(毫秒)
input bool   InpNotifyOnStart     = false;             // 启动时发一条测试推送(验证配置)

//================= DLL 导入(切换“算法交易”总开关) ===================
// 仅当 InpEnableKillSwitch 且 MQL_DLLS_ALLOWED 时才实际调用;
// 即使禁止DLL, EA 仍可加载运行, 只是该调用失败(会被告警捕获)。
#import "user32.dll"
   int  PostMessageW(long hWnd, int Msg, long wParam, long lParam);
   long GetAncestor(long hWnd, int gaFlags);
#import
#define WM_COMMAND        0x0111
#define MT_WMCMD_EXPERTS  32851   // MT5 “算法交易”按钮命令ID (源: MQL5 Code Base #39068)
#define GA_ROOT           2

//================= 全局状态 / State ==================================
CTrade   trade;
string   g_prefix      = "";      // GlobalVariable 命名空间前缀
string   g_acctStr     = "";      // 账户登录号(用于命名空间与日志标识)
double   g_startBal    = 0.0;
datetime g_dayDate     = 0;       // 当前日基线对应的服务器“日期”(0点)
double   g_dayStartEq  = 0.0;     // 当日起始净值
bool     g_latchDaily  = false;
bool     g_latchTotal  = false;
bool     g_latchProfit = false;
bool     g_killPending = false;   // 已投递关闭命令, 等待异步生效
uint     g_killSince   = 0;       // 投递时刻(GetTickCount)
uint     g_lastFailAlert = 0;     // 平仓失败告警节流
uint     g_lastPersist = 0;       // 持久化心跳节流(防GV过期/未落盘)
bool     g_busy        = false;   // 简单重入保护

//================= GlobalVariable 辅助 ===============================
double GVget(const string key,const double def)
  {
   const string n=g_prefix+key;
   return(GlobalVariableCheck(n) ? GlobalVariableGet(n) : def);
  }
void GVset(const string key,const double v){ GlobalVariableSet(g_prefix+key,v); }
void GVdel(const string key)
  {
   const string n=g_prefix+key;
   if(GlobalVariableCheck(n)) GlobalVariableDel(n);
  }

//================= 工具函数 =========================================
// 服务器时间的“当日0点”
datetime TodayServer()
  {
   MqlDateTime s;
   TimeToStruct(TimeCurrent(),s);
   s.hour=0; s.min=0; s.sec=0;
   return(StructToTime(s));
  }

//================= 生命周期 / Lifecycle ==============================
int OnInit()
  {
   g_acctStr = IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN));
   g_prefix  = "RG_"+g_acctStr+"_";

   trade.SetDeviationInPoints(InpSlippage<0 ? 0 : InpSlippage);
   trade.SetAsyncMode(false);

   if(InpResetState)
     {
      GVdel("StartBalance"); GVdel("DayDate"); GVdel("DayStartEq");
      GVdel("LatchDaily");   GVdel("LatchTotal"); GVdel("LatchProfit");
      if(GlobalVariableCheck("RG_STOP_ALL")) GlobalVariableDel("RG_STOP_ALL"); // 一并清除跨EA停止标志
      Print("RiskGuard["+g_acctStr+"]: 已重置记忆状态(含 RG_STOP_ALL)。");
     }

   //--- 起始余额: 输入>0 优先; 否则用已记忆值; 再否则取当前余额
   if(InpStartBalance>0.0)
      g_startBal=InpStartBalance;
   else
     {
      g_startBal=GVget("StartBalance",0.0);
      if(g_startBal<=0.0)
         g_startBal=AccountInfoDouble(ACCOUNT_BALANCE);
     }
   if(g_startBal<=0.0)
     {
      Print("RiskGuard["+g_acctStr+"]: 起始余额无效, 初始化失败。");
      return(INIT_FAILED);
     }
   GVset("StartBalance",g_startBal);

   //--- 日基线
   g_dayDate    =(datetime)(long)GVget("DayDate",0.0);
   g_dayStartEq =GVget("DayStartEq",0.0);
   const datetime today=TodayServer();
   if(g_dayDate!=today || g_dayStartEq<=0.0)
     {
      g_dayDate    =today;
      g_dayStartEq =AccountInfoDouble(ACCOUNT_EQUITY);
      GVset("DayDate",   (double)(long)g_dayDate);
      GVset("DayStartEq",g_dayStartEq);
      GVset("LatchDaily",0.0);            // 新的一天清日损latch
     }

   //--- latch
   g_latchDaily  =(GVget("LatchDaily", 0.0)>0.5);
   g_latchTotal  =(GVget("LatchTotal", 0.0)>0.5);
   g_latchProfit =(GVget("LatchProfit",0.0)>0.5);

   if(InpDailyLossPct<=0.0 && InpTotalLossPct<=0.0 && InpProfitPct<=0.0)
      Print("RiskGuard["+g_acctStr+"]: 警告——三项阈值均为0, 仅监控不会触发任何动作。");

   EventSetTimer(1);
   UpdatePanel();

   Print(StringFormat("RiskGuard[%s] 启动: 起始余额=%.2f 日损=%.2f%% 总损=%.2f%% 盈利=%.2f%% 回撤停止=%s 盈利停止=%s",
         g_acctStr,g_startBal,InpDailyLossPct,InpTotalLossPct,InpProfitPct,
         (InpStopOnLoss?"是":"否"),(InpStopOnProfit?"是":"否")));

   if(InpNotifyOnStart)
      Notify("✅RiskGuard 已启动",
             StringFormat("起始余额=%.2f, 日损=%.2f%%, 总损=%.2f%%, 盈利目标=%.2f%%, 回撤停止=%s, 盈利停止=%s",
                          g_startBal,InpDailyLossPct,InpTotalLossPct,InpProfitPct,
                          (InpStopOnLoss?"是":"否"),(InpStopOnProfit?"是":"否")));
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   Comment("");
   // 注意: 不删除 GlobalVariable —— latch/记忆需跨重启/重编译保留。
  }

void OnTick()
  {
   CheckRisk();
   ProcessKill();
   UpdatePanel();
  }

// 定时器保证: 即使无新tick也能完成 kill-switch 校验与日切换/面板刷新。
void OnTimer()
  {
   CheckRisk();
   ProcessKill();
   PersistHeartbeat();
   UpdatePanel();
  }

// 持久化心跳: MT5 GlobalVariable 约4周无访问会过期(终端在正常关闭时自动落盘)。
// 故周期性(约6小时)重写当前状态以刷新其存活时间, 防止长期运行中被自动清除。
void PersistHeartbeat()
  {
   const uint now=GetTickCount();
   if(g_lastPersist!=0 && (now-g_lastPersist)<21600000) return;   // 6 小时
   g_lastPersist=now;
   GVset("StartBalance",g_startBal);
   GVset("DayDate",   (double)(long)g_dayDate);
   GVset("DayStartEq",g_dayStartEq);
   GVset("LatchDaily", g_latchDaily ?1.0:0.0);
   GVset("LatchTotal", g_latchTotal ?1.0:0.0);
   GVset("LatchProfit",g_latchProfit?1.0:0.0);
  }

//================= 核心风控 / Core ===================================
void CheckRisk()
  {
   if(g_busy) return;
   g_busy=true;

   //--- 服务器日切换: 重置日基线与日损latch
   const datetime today=TodayServer();
   if(today!=g_dayDate)
     {
      g_dayDate    =today;
      g_dayStartEq =AccountInfoDouble(ACCOUNT_EQUITY);
      g_latchDaily =false;
      GVset("DayDate",   (double)(long)g_dayDate);
      GVset("DayStartEq",g_dayStartEq);
      GVset("LatchDaily",0.0);
     }

   const double equity   =AccountInfoDouble(ACCOUNT_EQUITY);
   const double dailyAmt  =InpDailyLossPct/100.0*g_startBal;
   const double totalAmt  =InpTotalLossPct/100.0*g_startBal;
   const double profitAmt =InpProfitPct  /100.0*g_startBal;

   const bool hitDaily =(InpDailyLossPct>0.0) && !g_latchDaily  && ((g_dayStartEq-equity)>=dailyAmt);
   const bool hitTotal =(InpTotalLossPct>0.0) && !g_latchTotal  && ((g_startBal  -equity)>=totalAmt);
   const bool hitProfit=(InpProfitPct   >0.0) && !g_latchProfit && ((equity-g_startBal )>=profitAmt);

   if(!(hitDaily||hitTotal||hitProfit)){ g_busy=false; return; }

   string reason="";
   if(hitDaily)  reason+=StringFormat("日损触发(净值回撤 %.2f≥%.2f); ",g_dayStartEq-equity,dailyAmt);
   if(hitTotal)  reason+=StringFormat("总损触发(净值回撤 %.2f≥%.2f); ",g_startBal-equity,totalAmt);
   if(hitProfit) reason+=StringFormat("盈利目标触发(净值盈利 %.2f≥%.2f); ",equity-g_startBal,profitAmt);

   //--- 先平仓; 必须确认平干净后才允许切换总开关
   const int remaining=FlattenAll();
   if(remaining>0)
     {
      const uint now=GetTickCount();
      if(now-g_lastFailAlert>5000)
        {
         g_lastFailAlert=now;
         const string m=StringFormat("平仓未完成(剩 %d 笔), 持续重试中; 暂不切换总开关。%s",remaining,reason);
         Alert("RiskGuard["+g_acctStr+"]: "+m);
         Notify("⚠RiskGuard 平仓未完成", m);
        }
      g_busy=false;
      return;                       // 不设latch, 下一tick继续重试直至平干净
     }

   //--- 已平干净: 置latch(防止实现亏损后每tick重复触发)
   if(hitDaily) { g_latchDaily =true; GVset("LatchDaily", 1.0); }
   if(hitTotal) { g_latchTotal =true; GVset("LatchTotal", 1.0); }
   if(hitProfit){ g_latchProfit=true; GVset("LatchProfit",1.0); }

   Alert(StringFormat("RiskGuard[%s]: 已平掉账户全部持仓。%s",g_acctStr,reason));
   Print("RiskGuard 触发: ",reason);
   Notify("🔴RiskGuard 已触发平仓", reason);

   //--- 停止开关按触发类型独立: 回撤(日损/总损)与盈利目标分别决定是否停EA
   const bool stopNow=(InpStopOnLoss   && (hitDaily||hitTotal))
                    ||(InpStopOnProfit && hitProfit);
   if(stopNow)
      RequestStopAll();

   g_busy=false;
  }

//--- 平掉账户全部持仓(+可选删全部挂单); 返回剩余持仓数(0=成功)
int FlattenAll()
  {
   const int tries=(InpCloseRetries<1?1:InpCloseRetries);
   for(int attempt=0; attempt<tries; attempt++)
     {
      if(InpDeletePendings)
         DeleteAllPendings();

      //--- 自底向上遍历(平仓会改变索引)
      for(int i=PositionsTotal()-1; i>=0; i--)
        {
         const ulong ticket=PositionGetTicket(i);   // 选中并返回ticket
         if(ticket==0) continue;
         const string sym=PositionGetString(POSITION_SYMBOL);
         trade.SetTypeFillingBySymbol(sym);
         if(!trade.PositionClose(ticket))
            PrintFormat("RiskGuard 平仓失败 ticket=%s retcode=%u %s",
                        (string)ticket,trade.ResultRetcode(),trade.ResultRetcodeDescription());
        }

      if(PositionsTotal()==0)
         return(0);
      Sleep(200);                    // 等待服务器移除已平持仓后再次校验
     }
   return(PositionsTotal());
  }

void DeleteAllPendings()
  {
   for(int i=OrdersTotal()-1; i>=0; i--)
     {
      const ulong ticket=OrderGetTicket(i);          // 选中并返回ticket
      if(ticket==0) continue;
      trade.OrderDelete(ticket);
     }
  }

//================= 停止所有EA交易 / Kill switch =====================
void RequestStopAll()
  {
   //--- 跨EA协作标志(其它EA可自行检查并自停)
   GlobalVariableSet("RG_STOP_ALL",1.0);

   //--- 已有一次切换在途时直接返回: 切换命令为异步, 在确认生效前
   //    TERMINAL_TRADE_ALLOWED 仍读到“开启”, 若此时另一阈值再次触发
   //    会二次投递 32851, 两次toggle = 关闭后又翻回开启(灾难)。
   if(g_killPending) return;

   if(!InpEnableKillSwitch)
     {
      Alert("RiskGuard["+g_acctStr+"]: 已置全局停止标志 RG_STOP_ALL=1(未启用总开关切换)。");
      Notify("🛑RiskGuard 已置停止标志", "RG_STOP_ALL=1 (未启用总开关切换)。");
      return;
     }
   if(!(bool)MQLInfoInteger(MQL_DLLS_ALLOWED))
     {
      Alert("RiskGuard["+g_acctStr+"]: 未允许DLL导入, 无法切换‘算法交易’总开关! 已置 RG_STOP_ALL=1, 请手动关闭算法交易。");
      Notify("⚠RiskGuard 无法关闭算法交易", "未允许DLL导入, 已置 RG_STOP_ALL=1, 请手动关闭算法交易。");
      return;
     }
   if(!(bool)TerminalInfoInteger(TERMINAL_TRADE_ALLOWED))
     {
      Print("RiskGuard["+g_acctStr+"]: 算法交易已处于关闭状态。");
      return;
     }

   //--- 投递切换命令(异步), 在 ProcessKill() 中校验是否真的关闭
   PostToggleAlgo();
   g_killPending=true;
   g_killSince  =GetTickCount();
   Print("RiskGuard["+g_acctStr+"]: 已投递关闭‘算法交易’命令, 等待确认...");
  }

void PostToggleAlgo()
  {
   long hChart=ChartGetInteger(0,CHART_WINDOW_HANDLE);
   long hMain =GetAncestor(hChart,GA_ROOT);
   if(hMain==0) hMain=hChart;
   PostMessageW(hMain,WM_COMMAND,MT_WMCMD_EXPERTS,0);
  }

// 异步校验: 切换开关需经终端UI线程处理, 故延时确认; 失败只告警不重投
// (避免“先前命令延迟生效 + 重投”把开关又翻回 ON 的隐性风险)。
void ProcessKill()
  {
   if(!g_killPending) return;

   if(!(bool)TerminalInfoInteger(TERMINAL_TRADE_ALLOWED))
     {
      g_killPending=false;
      Alert("RiskGuard["+g_acctStr+"]: 已停止所有EA交易(算法交易已关闭)。");
      Print("RiskGuard["+g_acctStr+"]: 算法交易已确认关闭。");
      Notify("🛑RiskGuard 已停止所有EA交易", "算法交易总开关已确认关闭。");
      return;
     }
   if(GetTickCount()-g_killSince>4000)
     {
      g_killPending=false;
      Alert("RiskGuard["+g_acctStr+"]: 切换‘算法交易’开关疑似失败! 请立即手动关闭算法交易。RG_STOP_ALL=1。");
      Notify("⚠RiskGuard 关闭算法交易疑似失败", "切换总开关未在限定时间内生效, 请立即手动关闭算法交易! RG_STOP_ALL=1。");
     }
  }

//================= 信息面板 / Dashboard =============================
string LatchStr(const double pct,const bool latched)
  {
   if(pct<=0.0) return("禁用");
   return(latched ? "已触发" : "监控中");
  }

void UpdatePanel()
  {
   if(!InpShowPanel) return;
   const double equity   =AccountInfoDouble(ACCOUNT_EQUITY);
   const double dailyAmt  =InpDailyLossPct/100.0*g_startBal;
   const double totalAmt  =InpTotalLossPct/100.0*g_startBal;
   const double profitAmt =InpProfitPct  /100.0*g_startBal;
   const string algo =((bool)TerminalInfoInteger(TERMINAL_TRADE_ALLOWED)?"开启":"关闭");
   const string dll  =((bool)MQLInfoInteger(MQL_DLLS_ALLOWED)?"是":"否");

   Comment(StringFormat(
      "===== RiskGuard 风控面板 =====\n"
      "账户: %s    持仓: %d 笔\n"
      "起始余额: %.2f    当前净值: %.2f\n"
      "日起始净值: %.2f\n"
      "日损 [%s]  当前回撤 %.2f / 限额 %.2f\n"
      "总损 [%s]  当前回撤 %.2f / 限额 %.2f\n"
      "盈利 [%s]  当前盈利 %.2f / 目标 %.2f\n"
      "回撤停止EA: %s    盈利停止EA: %s    算法交易: %s    DLL允许: %s",
      g_acctStr,PositionsTotal(),
      g_startBal,equity,g_dayStartEq,
      LatchStr(InpDailyLossPct,g_latchDaily), g_dayStartEq-equity, dailyAmt,
      LatchStr(InpTotalLossPct,g_latchTotal), g_startBal-equity,   totalAmt,
      LatchStr(InpProfitPct,   g_latchProfit),equity-g_startBal,   profitAmt,
      (InpStopOnLoss?"是":"否"),(InpStopOnProfit?"是":"否"),algo,dll));
  }

//================= Server酱 微信推送 / ServerChan =====================
// 统一入口: 受 InpEnableServerChan 控制; 自动附带账户/服务器/净值上下文。
// 注意: WebRequest 为阻塞调用且只能在EA中使用, 必须先在
//       工具>选项>EA交易 中把目标域名加入“允许WebRequest的URL列表”。
//       这些推送只在【极少发生】的风控事件触发, 不会每tick调用。
void Notify(const string title,const string detail)
  {
   if(!InpEnableServerChan) return;
   const double equity=AccountInfoDouble(ACCOUNT_EQUITY);
   string desp=
      "**"+detail+"**\n\n"
      +"- 账户: `"+g_acctStr+"`\n"
      +"- 服务器: `"+AccountInfoString(ACCOUNT_SERVER)+"`\n"
      +"- 当前净值: `"+DoubleToString(equity,2)+"`\n"
      +"- 起始余额: `"+DoubleToString(g_startBal,2)+"`\n"
      +"- 时间: `"+TimeToString(TimeCurrent(),TIME_DATE|TIME_SECONDS)+"`\n";
   if(!SendServerChan(title,desp))
      Print("RiskGuard["+g_acctStr+"]: Server酱推送失败。");
  }

bool SendServerChan(const string title,const string desp)
  {
   if(InpSendKey=="" || InpSendKey=="PUT_YOUR_SENDKEY_HERE")
     {
      Print("RiskGuard: Server酱 SENDKEY 未配置。");
      return(false);
     }

   string url="";
   if(StringCompare(InpServerChanMode,"turbo",false)==0)
      url="https://sctapi.ftqq.com/"+InpSendKey+".send";
   else if(StringCompare(InpServerChanMode,"sc3",false)==0)
     {
      if(InpServerChanUID=="")
        {
         Print("RiskGuard: sc3 模式缺少 UID。");
         return(false);
        }
      url="https://"+InpServerChanUID+".push.ft07.com/send/"+InpSendKey+".send";
     }
   else
     {
      Print("RiskGuard: 未知 Server酱 模式: ",InpServerChanMode);
      return(false);
     }

   const string headers="Content-Type: application/x-www-form-urlencoded\r\n";
   const string payload="title="+UrlEncode(title)+"&desp="+UrlEncode(desp);

   char post[];
   StringToCharArray(payload,post,0,WHOLE_ARRAY,CP_UTF8);
   int sz=ArraySize(post);
   if(sz>0) ArrayResize(post,sz-1);   // 去掉结尾的终止符0

   char   result[];
   string result_headers;
   ResetLastError();
   const int status=WebRequest("POST",url,headers,InpHttpTimeoutMs,post,result,result_headers);
   if(status==-1)
     {
      Print("RiskGuard: WebRequest 失败 Error=",GetLastError(),
            " (是否已把域名加入 WebRequest 白名单?) url=",url);
      return(false);
     }
   Print("RiskGuard: Server酱 status=",status," resp=",CharArrayToString(result,0,WHOLE_ARRAY,CP_UTF8));
   return(status>=200 && status<300);
  }

string UrlEncode(const string source)
  {
   uchar bytes[];
   StringToCharArray(source,bytes,0,WHOLE_ARRAY,CP_UTF8);
   string out="";
   for(int i=0;i<ArraySize(bytes);i++)
     {
      const uchar c=bytes[i];
      if(c==0) break;
      const bool safe=(c>='A'&&c<='Z')||(c>='a'&&c<='z')||(c>='0'&&c<='9')||
                      c=='-'||c=='_'||c=='.'||c=='~';
      if(safe)        out+=CharToString(c);
      else if(c==' ') out+="+";
      else            out+="%"+StringFormat("%02X",c);
     }
   return(out);
  }
//+------------------------------------------------------------------+
