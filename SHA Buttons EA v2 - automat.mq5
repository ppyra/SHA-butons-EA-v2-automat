#property copyright "Przemyslaw Pyra"
#property strict
#include <Trade/Trade.mqh>

CTrade trade;
// datetime
#define datetime double

input string InpIndicatorPath        = "Market\\Smoothed HeikenAshi MT5"; // relative path in MQL5/Indicators (no .ex5)
input bool   InpPassSmoothPeriod     = false;   // pass one int input to iCustom (only if your indicator expects it)
input int    InpSmoothPeriod         = 10;      // only if InpPassSmoothPeriod=true

// Manual / base lot
input double InpLots                 = 0.01;    // Fixed lot (used if risk% disabled)

// Risk sizing (0 = disabled)
input double InpMaxRiskPercent       = 0.0;     // Max risk per trade in % of BALANCE (0=off)

input ulong  InpMagic                = 24022026;

// SL settings (from LAST indicator candle)
input bool   InpSL_UseCurrentBar     = true;    // true=shift0 (forming), false=shift1 (closed)
input bool   InpSL_UseWick           = true;    // true=wick, false=body
input double InpSL_OffsetPips        = 5.0;     // SL buffer (pips)

// Spread filter
input bool   InpUseSpreadFilter      = true;
input double InpMaxSpreadPips        = 30.0;

// Trailing
input bool   InpUseTrailing          = true;
input double InpTrailStartPips       = 70.0;
input double InpTrailStepPips        = 50.0;

//-------------------- AUTO v2 --------------------
input bool   InpAutoTrade            = true;    // Enable automatic entries
input bool   InpUseCurrentCandleForBody = false;
// false = use CLOSED candles (Body[1] > Body[2])  [STABLE - recommended]
// true  = use CURRENT candle (Body[0] > Body[1]) [AGGRESSIVE]
input bool   InpOneTradePerBar       = true;    // Only one trade per candle
input double InpMinBodyPips          = 0.0;     // Optional: minimum SHA body size (pips). 0=off

//-------------------- Time filter (AUTO only) --------------------
input bool InpUseTimeFilter          = true;

input int  InpBlock1_StartHour       = 20;      // default: 20-02
input int  InpBlock1_EndHour         = 2;

input int  InpBlock2_StartHour       = 13;      // default: 13-15
input int  InpBlock2_EndHour         = 15;

//-------------------- Buttons --------------------
string BTN_BUY  = "SHA_BTN_BUY";
string BTN_SELL = "SHA_BTN_SELL";

//-------------------- Indicator handle + detected buffers --------------------
int  g_indHandle = INVALID_HANDLE;
int  g_bufO=-1, g_bufH=-1, g_bufL=-1, g_bufC=-1;
bool g_buffersReady=false;

// Auto control
datetime g_lastAutoTradeBarTime = 0;

//-------------------- Pip helpers --------------------
double PipSizePoints()
{
   // 5/3 digits -> 1 pip = 10 points. Others -> 1 pip = 1 point.
   if(_Digits == 3 || _Digits == 5) return 10.0;
   return 1.0;
}
double PipsToPrice(const double pips)
{
   return pips * PipSizePoints() * _Point;
}
double PriceToPips(const double priceDist)
{
   double pip = PipsToPrice(1.0);
   if(pip <= 0) return 0.0;
   return priceDist / pip;
}

//-------------------- Time filter helpers --------------------
bool IsHourInRange(int hour, int startH, int endH)
{
   // treat equal as disabled range
   if(startH == endH)
      return false;

   // normal range (e.g. 13-15 means 13:00 <= t < 15:00)
   if(startH < endH)
      return (hour >= startH && hour < endH);

   // cross midnight (e.g. 20-2 means hour>=20 OR hour<2)
   return (hour >= startH || hour < endH);
}

bool IsBlockedByTime()
{
   if(!InpUseTimeFilter) return false;

   MqlDateTime s;
   TimeToStruct(TimeTradeServer(), s);
   int hour = s.hour;

   if(IsHourInRange(hour, InpBlock1_StartHour, InpBlock1_EndHour)) return true;
   if(IsHourInRange(hour, InpBlock2_StartHour, InpBlock2_EndHour)) return true;

   return false;
}


//-------------------- UI --------------------
void CreateButton(const string name, const string text, int x, int y, int w, int h, color bg)
{
   if(ObjectFind(0, name) >= 0) ObjectDelete(0, name);

   ObjectCreate(0, name, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, name, OBJPROP_YSIZE, h);
   ObjectSetString (0, name, OBJPROP_TEXT, text);
   ObjectSetInteger(0, name, OBJPROP_COLOR, clrWhite);
   ObjectSetInteger(0, name, OBJPROP_BGCOLOR, bg);
   ObjectSetInteger(0, name, OBJPROP_BORDER_COLOR, clrBlack);
   ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 10);
}

//-------------------- Spread filter --------------------
bool SpreadOK()
{
   if(!InpUseSpreadFilter) return true;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(ask <= 0 || bid <= 0) return false;

   double spreadPoints = (ask - bid) / _Point;
   double spreadPips   = spreadPoints / PipSizePoints();

   return (spreadPips <= InpMaxSpreadPips);
}

//-------------------- SL validation (Stops level / Freeze level + sanity) --------------------
bool NormalizeAndValidateSL(const bool isBuy, double &slPrice)
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid<=0 || ask<=0) return false;

   double mid = (bid + ask) / 2.0;

   // sanity: if SL is >20% away from price => wrong buffers
   if(MathAbs(slPrice - mid) > mid * 0.20)
   {
      Print("SL sanity FAIL: SL=", DoubleToString(slPrice,_Digits),
            " mid=", DoubleToString(mid,_Digits),
            " => wrong indicator buffers/path.");
      return false;
   }

   int stopsLevel  = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevel = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   int minLevelPts = MathMax(stopsLevel, freezeLevel);
   double minDist  = minLevelPts * _Point;

   slPrice = NormalizeDouble(slPrice, _Digits);

   if(isBuy)
   {
      double maxSL = bid - minDist;
      if(slPrice >= maxSL) slPrice = NormalizeDouble(maxSL, _Digits);
      if(slPrice >= bid) return false;
   }
   else
   {
      double minSL = ask + minDist;
      if(slPrice <= minSL) slPrice = NormalizeDouble(minSL, _Digits);
      if(slPrice <= ask) return false;
   }
   return true;
}

//-------------------- Copy single value from a buffer --------------------
bool Copy1(const int buf, const int shift, double &out)
{
   double tmp[1];
   if(CopyBuffer(g_indHandle, buf, shift, 1, tmp) != 1) return false;
   if(tmp[0] == EMPTY_VALUE) return false;
   out = tmp[0];
   return true;
}

//-------------------- AUTO detect OHLC buffers --------------------
bool DetectOHLBuffers()
{
   if(g_indHandle == INVALID_HANDLE) return false;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid<=0 || ask<=0) return false;
   double mid = (bid + ask) / 2.0;

   int shiftTest = 1; // closed bar for detection

   #define MAXB 20
   double v[MAXB+1];
   for(int i=0;i<=MAXB;i++) v[i]=EMPTY_VALUE;

   for(int b=0;b<=MAXB;b++)
   {
      double val;
      if(Copy1(b, shiftTest, val))
         v[b]=val;
   }

   for(int o=0;o<=MAXB;o++)
   for(int h=0;h<=MAXB;h++)
   for(int l=0;l<=MAXB;l++)
   for(int c=0;c<=MAXB;c++)
   {
      if(o==h || o==l || o==c || h==l || h==c || l==c) continue;
      if(v[o]==EMPTY_VALUE || v[h]==EMPTY_VALUE || v[l]==EMPTY_VALUE || v[c]==EMPTY_VALUE) continue;

      double O=v[o], H=v[h], L=v[l], C=v[c];

      if(MathAbs(C-mid) > mid*0.10) continue;          // near price
      if(H < MathMax(O,C)) continue;
      if(L > MathMin(O,C)) continue;

      g_bufO=o; g_bufH=h; g_bufL=l; g_bufC=c;
      g_buffersReady=true;

      Print("Detected SHA buffers: O=",g_bufO," H=",g_bufH," L=",g_bufL," C=",g_bufC);
      return true;
   }

   return false;
}

//-------------------- Get SHA OHLC using detected buffers --------------------
bool GetSHA_OHLC(const int shift, double &O, double &H, double &L, double &C)
{
   if(!g_buffersReady) return false;

   if(!Copy1(g_bufO, shift, O)) return false;
   if(!Copy1(g_bufH, shift, H)) return false;
   if(!Copy1(g_bufL, shift, L)) return false;
   if(!Copy1(g_bufC, shift, C)) return false;

   return true;
}

//-------------------- SL from LAST indicator candle (your rule) --------------------
bool CalcSLForOrder(const bool isBuy, double &outSL)
{
   int shift = InpSL_UseCurrentBar ? 0 : 1;

   double O,H,L,C;
   if(!GetSHA_OHLC(shift, O,H,L,C))
   {
      Print("Cannot read SHA OHLC at shift=", shift);
      return false;
   }

   double offset = PipsToPrice(InpSL_OffsetPips);

   if(isBuy)
   {
      // BUY: under wick/body of LAST candle
      double base = InpSL_UseWick ? L : MathMin(O,C);
      outSL = base - offset;
   }
   else
   {
      // SELL: above wick/body of LAST candle
      double base = InpSL_UseWick ? H : MathMax(O,C);
      outSL = base + offset;
   }

   outSL = NormalizeDouble(outSL, _Digits);
   return true;
}

//-------------------- Volume normalization --------------------
double NormalizeVolume(double vol)
{
   double vmin = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double vstep= SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(vol < vmin) vol = vmin;
   if(vol > vmax) vol = vmax;

   if(vstep > 0)
      vol = MathFloor(vol / vstep) * vstep;

   return NormalizeDouble(vol, 4);
}

//-------------------- Risk-based lot sizing (optional) --------------------
double CalcLotsByRisk(const bool isBuy, const double slPrice)
{
   if(InpMaxRiskPercent <= 0.0)
      return NormalizeVolume(InpLots);

   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   if(bal <= 0)
      return NormalizeVolume(InpLots);

   double riskMoney = bal * (InpMaxRiskPercent / 100.0);
   if(riskMoney <= 0)
      return NormalizeVolume(InpLots);

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid<=0 || ask<=0)
      return NormalizeVolume(InpLots);

   double entry = isBuy ? ask : bid;
   double dist  = MathAbs(entry - slPrice);
   if(dist <= 0)
      return NormalizeVolume(InpLots);

   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0 || tickValue <= 0)
      return NormalizeVolume(InpLots);

   double valuePerPriceUnitPerLot = tickValue / tickSize;     // $ per 1.0 price move for 1 lot
   double lossPerLot = dist * valuePerPriceUnitPerLot;        // $ loss for 1 lot at SL distance

   if(lossPerLot <= 0)
      return NormalizeVolume(InpLots);

   double lots = riskMoney / lossPerLot;
   return NormalizeVolume(lots);
}

//-------------------- AUTO rule: body must be growing + optional min body --------------------
bool CanOpenTradeByBodyRule(bool &isBuyOut)
{
   int shiftCurr, shiftPrev;

   if(InpUseCurrentCandleForBody)
   {
      shiftCurr = 0;
      shiftPrev = 1;
   }
   else
   {
      shiftCurr = 1;
      shiftPrev = 2;
   }

   double O0,H0,L0,C0;
   double O1,H1,L1,C1;

   if(!GetSHA_OHLC(shiftCurr, O0,H0,L0,C0)) return false;
   if(!GetSHA_OHLC(shiftPrev, O1,H1,L1,C1)) return false;

   double bodyCurrPrice = MathAbs(C0 - O0);
   double bodyPrevPrice = MathAbs(C1 - O1);

   double bodyCurrPips = PriceToPips(bodyCurrPrice);
   double bodyPrevPips = PriceToPips(bodyPrevPrice);

   // OPTIONAL: minimum body filter (anti-consolidation)
   if(InpMinBodyPips > 0.0 && bodyCurrPips < InpMinBodyPips)
      return false;

   // RULE: current body must be bigger than previous
   if(bodyCurrPrice <= bodyPrevPrice)
      return false;

   // Direction from candle color
   if(C0 > O0)      isBuyOut = true;
   else if(C0 < O0) isBuyOut = false;
   else             return false;

   return true;
}

//-------------------- One trade per bar (AUTO only) --------------------
bool AutoTradeAllowedNow()
{
   if(!InpOneTradePerBar) return true;

   datetime barTime = iTime(_Symbol, _Period, 0);
   if(barTime == 0) return false;

   if(barTime == g_lastAutoTradeBarTime)
      return false;

   g_lastAutoTradeBarTime = barTime;
   return true;
}

//-------------------- Trading --------------------
bool OpenMarket(const bool isBuy)
{
   if(g_indHandle == INVALID_HANDLE || !g_buffersReady)
   {
      Print("Trade blocked: indicator not ready (handle/buffers).");
      return false;
   }

   if(!SpreadOK())
   {
      Print("Spread filter blocks entry (too high).");
      return false;
   }

   double sl;
   if(!CalcSLForOrder(isBuy, sl))
   {
      Print("Cannot calculate SL from indicator buffers.");
      return false;
   }

   if(!NormalizeAndValidateSL(isBuy, sl))
   {
      Print("Trade blocked: SL invalid after validation.");
      return false;
   }

   double lots = CalcLotsByRisk(isBuy, sl);

   trade.SetExpertMagicNumber((int)InpMagic);
   trade.SetDeviationInPoints(50);

   bool ok;
   if(isBuy)
      ok = trade.Buy(lots, _Symbol, 0.0, sl, 0.0, "SHA BUY");
   else
      ok = trade.Sell(lots, _Symbol, 0.0, sl, 0.0, "SHA SELL");

   if(!ok)
      Print("Order failed. retcode=", trade.ResultRetcode(), "  ", trade.ResultRetcodeDescription());

   return ok;
}

//-------------------- Trailing (never moves SL backwards, ticket-safe) --------------------
void ProcessTrailing()
{
   if(!InpUseTrailing) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid<=0 || ask<=0) return;

   double pipPrice = PipsToPrice(1.0);

   int stopsLevel  = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevel = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   int minPts      = MathMax(stopsLevel, freezeLevel);
   double minDist  = minPts * _Point;

   for(int i = PositionsTotal()-1; i >= 0; --i)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;

      long magic = (long)PositionGetInteger(POSITION_MAGIC);
      if((ulong)magic != InpMagic) continue;

      long   type      = (long)PositionGetInteger(POSITION_TYPE);
      double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl        = PositionGetDouble(POSITION_SL);

      // Profit in pips
      double profitPips = 0.0;
      if(type == POSITION_TYPE_BUY) profitPips = (bid - openPrice) / pipPrice;
      else                         profitPips = (openPrice - ask) / pipPrice;

      if(profitPips < InpTrailStartPips)
         continue;

      double newSL = 0.0;

      if(type == POSITION_TYPE_BUY)
      {
         newSL = bid - PipsToPrice(InpTrailStepPips);

         double maxSL = bid - minDist;
         if(newSL > maxSL) newSL = maxSL;

         newSL = NormalizeDouble(newSL, _Digits);

         if(newSL >= bid) continue;

         // NEVER move backwards
         if(sl > 0.0 && newSL <= sl) continue;

         trade.SetExpertMagicNumber((int)InpMagic);

         if(!trade.PositionModify(ticket, newSL, 0.0))
            Print("Trailing BUY modify failed. ticket=", ticket,
                  " retcode=", trade.ResultRetcode(), " ", trade.ResultRetcodeDescription());
      }
      else // SELL
      {
         newSL = ask + PipsToPrice(InpTrailStepPips);

         double minSL = ask + minDist;
         if(newSL < minSL) newSL = minSL;

         newSL = NormalizeDouble(newSL, _Digits);

         if(newSL <= ask) continue;

         // NEVER move backwards (for SELL SL goes DOWN)
         if(sl > 0.0 && newSL >= sl) continue;

         trade.SetExpertMagicNumber((int)InpMagic);

         if(!trade.PositionModify(ticket, newSL, 0.0))
            Print("Trailing SELL modify failed. ticket=", ticket,
                  " retcode=", trade.ResultRetcode(), " ", trade.ResultRetcodeDescription());
      }
   }
}

//-------------------- MT5 Events --------------------
int OnInit()
{
   // Create indicator handle
   if(InpPassSmoothPeriod)
      g_indHandle = iCustom(_Symbol, _Period, InpIndicatorPath, InpSmoothPeriod);
   else
      g_indHandle = iCustom(_Symbol, _Period, InpIndicatorPath);

   if(g_indHandle == INVALID_HANDLE)
   {
      Print("ERROR: iCustom failed for: ", InpIndicatorPath,
            " (If indicator is under Market folder, path must be Market\\\\Name)");
   }
   else
   {
      Print("Indicator handle OK: ", InpIndicatorPath, " handle=", g_indHandle);
      DetectOHLBuffers();
   }

   // Buttons
   CreateButton(BTN_BUY,  "BUY",  10, 20, 70, 28, clrGreen);
   CreateButton(BTN_SELL, "SELL", 90, 20, 70, 28, clrRed);

   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   ObjectDelete(0, BTN_BUY);
   ObjectDelete(0, BTN_SELL);

   if(g_indHandle != INVALID_HANDLE)
      IndicatorRelease(g_indHandle);
}

void OnTick()
{
   // ensure buffers detected
   if(g_indHandle != INVALID_HANDLE && !g_buffersReady)
      DetectOHLBuffers();

   // trailing always
   ProcessTrailing();

   // AUTO entries
   if(!InpAutoTrade) return;

   // Time blocks apply to AUTO only
   if(IsBlockedByTime())
      return;

   if(g_indHandle == INVALID_HANDLE || !g_buffersReady) return;
   if(!SpreadOK()) return;

   bool isBuy;
   if(!CanOpenTradeByBodyRule(isBuy)) return;

   if(!AutoTradeAllowedNow()) return;

   OpenMarket(isBuy);
}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id != CHARTEVENT_OBJECT_CLICK) return;

   // Manual clicks ignore time blocks (as requested: time filter is AUTO only)
   if(sparam == BTN_BUY)  OpenMarket(true);
   if(sparam == BTN_SELL) OpenMarket(false);
}
