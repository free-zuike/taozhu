<template>
  <view class="page" :style="tv">
  <image v-if="patternSrc" class="bg-pattern" :src="patternSrc" mode="aspectFill" />
    <!-- 头部：饭店 / 日期 / 复制上一笔（dateRows 批量直编：只改日期，店铺=该日固定） -->
    <view v-if="!isDateRows" class="head-row">
      <picker class="field" mode="selector" :range="clientNames" @change="onClient">
        <view class="field-inner">
          <text class="label">饭店</text>
          <text :class="['value', { placeholder: !clientId }]">{{ clientId ? clientName : '请选择饭店' }}</text>
        </view>
      </picker>
      <picker class="field" mode="date" :value="date" @change="onDate">
        <view class="field-inner">
          <text class="label">日期</text>
          <text class="value">{{ date }}</text>
        </view>
      </picker>
      <view class="ic-btn" :class="{ disabled: loading }" @click="copyLast"><text class="mi">&#xe14d;</text></view>
      <view class="ic-btn" :class="{ disabled: loading }" @click="showCostOrderDlg"><text class="ic-txt" style="font-size:22rpx">价序</text></view>
      <view class="ic-btn ai" :class="{ disabled: aiBusy }" @click="aiMenu"><text class="mi">&#xe1ec;</text></view>
    </view>
    <!-- 批量直编头：卡片式对齐 App _infoCard（店铺/日期/整单凭证各行分层 + AI 操作行；不挤一排） -->
    <view v-if="isDateRows" class="info-card">
      <picker class="info-field" mode="selector" :range="clientNames" @change="onClient">
        <view class="field-inner">
          <text class="label">饭店</text>
          <text :class="['value', { placeholder: !clientId }]">{{ clientId ? clientName : '请选择饭店' }}</text>
        </view>
      </picker>
      <picker class="info-field" mode="date" :value="date" @change="onDate">
        <view class="field-inner">
          <text class="label">批量日期（全部行改期）</text>
          <text class="value">{{ date }}</text>
        </view>
      </picker>
      <view class="voucher-tile" @click="showBatchAttach">
        <view class="v-ic"><text class="mi">&#xe3f4;</text></view>
        <view class="v-main">
          <text class="v-tx">整单凭证（自动关联全部商品）</text>
          <text class="v-sub">上传一张凭证自动存到该单每个商品行</text>
        </view>
        <text class="v-arrow">›</text>
      </view>
      <view class="ops-row">
        <view class="ic-btn ai" :class="{ disabled: aiBusy }" @click="aiMenu"><text class="mi">&#xe1ec;</text></view>
      </view>
    </view>
    <text v-if="isDateRows" class="batch-hint">该日 {{ rows.length }} 行 · 保存按原单分组提交</text>

    <!-- AI 识别状态（识别中 / 语音原文） -->
    <view v-if="aiBusy" class="ai-tip">{{ aiTip }}</view>

    <!-- 明细行 -->
    <view v-for="(row, i) in rows" :key="i">
      <view class="ins-bar" @click="insertRow(i)">
        <view class="ins-line"></view><text class="ins-tx">＋ 在此上方插入</text><view class="ins-line"></view>
      </view>
      <view class="row-card">
        <view class="head-row">
          <text class="idx">{{ i + 1 }}</text>
          <input class="goods-field" :class="{ ph: !row.itemName }" v-model="row.itemName" placeholder="选商品（可输入或选择）" @blur="onItemInput(i)" @input="onItemTyping(i, $event)" />
          <text class="ret-btn" :class="{ on: isReturnRow(row) }" @click.stop="toggleReturn(i)">{{ isReturnRow(row) ? '退货' : '退' }}</text>
          <text v-if="row.rowId" class="att-btn" @click.stop="showRowAttach(row)"><text class="mi">&#xe3f4;</text></text>
          <text class="del mi" @click="rows.splice(i, 1)">&#xe872;</text>
        </view>
        <view v-if="suggest && suggest.i === i && suggest.list.length" class="sug-list">
          <view v-for="(s, si) in suggest.list" :key="s.id" class="sug-item" @touchstart.stop.prevent="pickSuggest(i, s)" @mousedown.prevent.stop="pickSuggest(i, s)">
            <text class="sug-name">{{ s.name }}</text>
            <text v-if="s.count_unit" class="sug-cat">{{ s.count_unit }}</text>
          </view>
        </view>
        <input class="unit-field" :class="{ ph: !row.unit }" v-model="row.unit" placeholder="单位（可手动填写）" @blur="onUnitBlur(i)" />
        <view class="price-hint" :class="{ ph: !row.priceLabel }">{{ row.priceLabel || '输入商品名自动带出单位与价格' }}</view>
        <picker class="date-pick" mode="date" :value="row.happenedAt || date" @change="(e: any) => (row.happenedAt = e.detail.value)">
          <view class="row-date">该行日期：{{ (row.happenedAt || date).slice(5) }}　点此修改</view>
        </picker>
        <view class="num-row">
          <view class="num-col">
            <text class="num-label">数量</text>
            <input class="num" type="digit" v-model="row.quantity" placeholder="0" />
          </view>
          <view class="num-col">
            <text class="num-label">售价（可直接改）</text>
            <input class="num" type="digit" v-model="row.salePrice" placeholder="0" />
          </view>
        </view>
        <view v-if="!isStaff" class="num-row">
          <view class="num-col">
            <text class="num-label">进价（留空=最近进货价，填写按手动）</text>
            <input class="num" type="digit" v-model="row.cost" placeholder="0" />
          </view>
        </view>
        <view class="amt-line">金额 <text class="amt">{{ rowAmountText(row) }}</text></view>
        <input class="row-note" v-model="row.note" placeholder="行备注（选填）" />
        <!-- 行上移/下移（批次内商品顺序调整；放行底部不挤商品名，保存按数组序重排 sort） -->
        <view class="mv-row">
          <text class="mv mi" :class="{ off: i === 0 }" @click="moveRow(i, -1)">&#xe5d8;</text>
          <text class="mv mi" :class="{ off: i === rows.length - 1 }" @click="moveRow(i, 1)">&#xe5db;</text>
          <text class="mv-tx">调整该行顺序</text>
        </view>
      </view>
    </view>
    <input v-if="!isDateRows" class="ipt-note" v-model="note" placeholder="整单备注（选填，如：赊账/送货单号…）" />

    <!-- 底部固定悬浮栏（对齐 App：合计+添加+提交同一行固定底部，滚动列表时始终可见） -->
    <view class="bottom-bar">
      <view class="footer">
        <button class="btn-add" @click="addRow">+ 添加商品</button>
        <button v-if="!isDateRows" class="btn-voucher" @click="pickVoucher">{{ pendingGroups.length > 0 ? `${pendingGroups.length} 张凭证已选` : (pendingPhoto ? '✓ 凭证已选' : '📎 凭证') }}</button>
        <view class="total-wrap">
          <text class="total">合计 <text class="total-num">¥{{ fmtAmount(grossTotal) }}</text></text>
          <text v-if="returnTotal < 0" class="total-ret">退货 -¥{{ fmtAmount(-returnTotal) }}</text>
        </view>
        <button class="btn-submit" :disabled="saving" @click="submit">{{ saving ? '提交中…' : (isDateRows ? '保存该日修改' : (editId ? '保存修改' : '提交出货单')) }}</button>
      </view>
    </view>

    <!-- 新商品入库弹窗（分类两级联动：先一级后二级，对齐 App；未匹配商品不静默丢弃） -->
    <view v-if="newItemDlg" class="mask" @click="newItemDlg = false">
      <view class="sheet" @click.stop>
        <text class="s-title">新商品入库</text>
        <text class="s-sub">「{{ newPending.join('、') }}」不在商品库，是否加入？</text>
        <picker class="pk" mode="selector" :range="newTopNames" :value="newTopIdx" @change="onNewTop">
          <view class="pk-inner">
            <text class="label">一级分类</text>
            <text :class="['value', { placeholder: newTopIdx === 0 }]">{{ newTopNames[newTopIdx] || '未分类' }}</text>
          </view>
        </picker>
        <picker v-if="newTopIdx > 0" class="pk" mode="selector" :range="newSubNames" :value="newSubIdx" @change="onNewSub">
          <view class="pk-inner">
            <text class="label">二级分类</text>
            <text :class="['value', { placeholder: newSubIdx === 0 }]">{{ newSubNames[newSubIdx] || '未分类' }}</text>
          </view>
        </picker>
        <view class="dlg-ops">
          <button class="btn-cancel" @click="newItemDlg = false; newItemResolve(false)">不加入</button>
          <button class="btn-ok" @click="doCreateNewItems()">加入商品库</button>
        </view>
      </view>
    </view>

    <!-- 进价自动带出顺序（对齐 App：进价留空按顺序取第一个有效值填入，可再手改） -->
    <view v-if="costDlg" class="mask" @click="costDlg = false">
      <view class="sheet" @click.stop>
        <text class="s-title">进价自动带出顺序</text>
        <text class="s-sub">进价留空时按此顺序取第一个有效值；可再手改/清空</text>
        <view v-for="(s, i) in costOrderEdit" :key="s" class="cost-row">
          <text class="cost-idx">{{ i + 1 }}.</text>
          <text class="cost-name">{{ COST_LABEL[s] }}</text>
          <view class="cost-ops">
            <text class="cost-op" :class="{ off: i === 0 }" @click="moveCost(i, -1)">↑</text>
            <text class="cost-op" :class="{ off: i === costOrderEdit.length - 1 }" @click="moveCost(i, 1)">↓</text>
          </view>
        </view>
        <view class="dlg-ops">
          <button class="btn-cancel" @click="costDlg = false">取消</button>
          <button class="btn-ok" @click="saveCostOrder">保存</button>
        </view>
      </view>
    </view>

    <!-- 附件查看/上传/删除：全屏大图查看器（对齐 App：点击直接全屏，有图看大图，无图全屏空态可添加） -->
    <view v-if="attach.show" class="viewer" @click.stop>
      <swiper v-if="attach.list.length > 0" class="viewer-swiper" :current="attach.index" @change="onViewerChange">
        <swiper-item v-for="a in attach.list" :key="a.key">
          <image class="viewer-img" :src="attachmentUrl(a.key)" mode="aspectFit" @click.stop />
        </swiper-item>
      </swiper>
      <view v-else class="viewer-empty">
        <text class="viewer-empty-tx">暂无凭证，点上方「添加」上传</text>
      </view>
      <view class="viewer-top">
        <text class="viewer-close" @click="closeAttach">✕</text>
        <text class="viewer-count">{{ attach.list.length > 0 ? attach.index + 1 + '/' + attach.list.length : '' }}</text>
        <view class="viewer-ops">
          <text v-if="attach.canEdit" class="viewer-op" @click="uploadAttach">添加</text>
          <text v-if="attach.list.length > 0" class="viewer-op" @click="downloadAttach">下载</text>
          <text v-if="attach.list.length > 0 && attach.canEdit" class="viewer-op viewer-op-del" @click="removeAttach(attach.list[attach.index].key)">删除</text>
        </view>
      </view>
    </view>
  </view>
</template>

<script setup lang="ts">
import { useThemeVars } from '../../theme';
const { tv, patternSrc } = useThemeVars();
import { computed, ref } from 'vue';
import { onLoad, onShow, onHide, onBackPress } from '@dcloudio/uni-app';
import { request, getToken, getRole, uploadAi, uploadAttachment, getAttachments, deleteAttachment, attachmentUrl } from '../../api';
import { fmtAmount, initRounding } from '../../utils/money';
import { onWs, offWs } from '../../ws';

interface Price { id: string; unit: string; sale_price: number; purchase_price: number; per?: number; stock?: number }
interface Item { id: string; name: string; prices: Price[]; count_unit?: string }
interface Row {
  itemId: string; itemName: string; prices: Price[];
  priceId: string; priceLabel: string; unit: string;
  quantity: string; salePrice: string; countQty: string;
  countUnit: string; // 商品计数单位（袋/个…，有才显示折合计数输入框）
  happenedAt: string; // 行独立日期（缺省用单据日期；对齐 App 行级日期）
  note: string; // 行级备注（缺省空；对齐 App 行备注）
  rowId: string; // 原明细行 id（dateRows 批量编辑保留，保存时不换 id=附件不孤儿）
  orderId: string; // 原出货单 id（dateRows 按原单分组 PATCH）
  cost: string; // 手动进价（留空=跟随最近进货价，填写覆盖；店员不可见/不生效）
}

const clientId = ref('');
const clientName = ref('');
const clientNames = ref<string[]>([]);
const clients = ref<Array<{ id: string; name: string }>>([]);
const items = ref<Item[]>([]);
const suggest = ref<{ i: number; list: Item[] } | null>(null); // 商品输入联想：当前行 + 候选
const itemNames = ref<string[]>([]);
const date = ref('');
const note = ref(''); // 整单备注（对齐 App：单据级备注，提交时挂各行）
const rows = ref<Row[]>([]);
const isStaff = getRole() === 'staff'; // 店员不显示进价框（提交手动价被后端忽略）
const saving = ref(false);
const loading = ref(false);
const editId = ref(''); // 非空 = 编辑已有出货单（账本进入，提交走 PATCH）
const isDateRows = ref(false); // 批量直编模式=账本某日进入（该日全部行平铺，按原单分组 PATCH，对齐 App dateRows）
const aiBusy = ref(false);
const aiTip = ref('');
// 识别原图/手动凭证：提交后上传（手动凭证=单据级；AI 识别=按批次行级"批对批"）
const pendingPhoto = ref('');
// AI 识别批次附件：每次拍照识别=一组 {fp, rowIds}（图挂到该次识别填充的商品行，提交后逐组逐行上传）
const pendingGroups = ref<Array<{ fp: string; rowIds: string[] }>>([]);
// 行级 id 预生成（提交带 id=服务端据此落行，行级附件不孤儿；与 insertRow 同款）
const genRowId = () => `si${Date.now()}${Math.floor(Math.random() * 0x7fffffff)}`;

// 新商品入库弹窗（两级分类联动，对齐 App：一级分类 → 二级分类）
const newItemDlg = ref(false);
const newPending = ref<string[]>([]);
const newCats = ref<Array<{ id: string; name: string; parent_id?: string }>>([]);
const newTopIdx = ref(0); // 0=未分类
const newSubIdx = ref(0);
let newItemResolve: (v: boolean) => void = () => {};
const newTopList = computed(() => newCats.value.filter((c) => !c.parent_id));
const newTopNames = computed(() => ['未分类', ...newTopList.value.map((c) => c.name)]);
const newSubList = computed(() => {
  const top = newTopList.value[newTopIdx.value - 1];
  return top ? newCats.value.filter((c) => c.parent_id === top.id) : [];
});
const newSubNames = computed(() => ['未分类', ...newSubList.value.map((c) => c.name)]);
function onNewTop(e: any) { newTopIdx.value = Number(e.detail.value); newSubIdx.value = 0; }
function onNewSub(e: any) { newSubIdx.value = Number(e.detail.value); }

onLoad((options) => {
  editId.value = options?.id || '';
  if (editId.value) uni.setNavigationBarTitle({ title: '编辑出货单' });
  // 批量直编（对齐 App dateRows）：账本日期栏进入，该日全部行平铺、按原单分组 PATCH
  if (options?.dateRows === '1' && options?.date) {
    isDateRows.value = true;
    date.value = options.date;
    uni.setNavigationBarTitle({ title: `批量编辑 ${options.date.slice(5)}` });
  }
  // 批量直编按店铺隔离（账本日期栏进入时带 client_id 参数；全店视图进入不带=该日全部店铺行平铺）
  if (options?.client_id) clientId.value = String(options.client_id);
});

// 金额舍入配置变更（其他端改设置）→ 先刷新本地口径再触发页面重渲（合计/行金额按新位数显示）
onShow(() => onWs('rounding', refreshRounding));
onHide(() => offWs('rounding', refreshRounding));
function refreshRounding() {
  rows.value = [...rows.value]; // 浅拷贝触发模板重渲（fmtAmount 读最新本地口径）
}

// 出货/退货拆分（对齐 App：合计只显示正常出货，退货单列）
const grossTotal = computed(() =>
  rows.value.reduce((s, r) => {
    const q = Number(r.quantity) || 0;
    return s + (q > 0 ? q * (Number(r.salePrice) || 0) : 0);
  }, 0),
);
const returnTotal = computed(() =>
  rows.value.reduce((s, r) => {
    const q = Number(r.quantity) || 0;
    return s + (q < 0 ? q * (Number(r.salePrice) || 0) : 0);
  }, 0),
);
/// 退货行（数量为负）：金额显示 -¥9.00
const isReturnRow = (r: Row) => (Number(r.quantity) || 0) < 0;
const rowAmountText = (r: Row) => {
  const v = (Number(r.quantity) || 0) * (Number(r.salePrice) || 0);
  return `${v < 0 ? '-' : ''}¥${fmtAmount(Math.abs(v))}`;
};
/// 退/退货切换（对齐 App 退货按钮）：数量取反；空/0 时默认 -1，方便直接改数量
function toggleReturn(i: number) {
  const r = rows.value[i];
  if (!r) return;
  const q = Number(r.quantity) || 0;
  r.quantity = q === 0 ? '-1' : String(-q);
}

/** 折合计数由商品管理 per 统一决定（不再交易页手填）：per>0 → 数量×per；否则不折合（对齐 App _autoCount） */
function countQtyOf(r: Row): number | null {
  const pr = r.prices.find((p) => p.id === r.priceId);
  const per = Number((pr as any)?.per || 0);
  const qty = Number(r.quantity) || 0;
  const ac = per > 0 ? Math.round(qty * per * 100) / 100 : qty;
  return ac !== qty ? ac : null;
}

onShow(async () => {
  if (!getToken()) {
    uni.reLaunch({ url: '/pages/login/login' });
    return;
  }
  initRounding(); // 金额舍入口径（展示/本地预览按配置，服务器为最终权威）
  if (!isDateRows.value) date.value = todayLocal(); // dateRows 模式保持传入的批量日期
  // 加载饭店与商品（懒加载，进入页面即拉取）
  try {
    const [c, i] = await Promise.all([
      request<{ clients: Array<{ id: string; name: string }> }>('/clients', 'GET'),
      request<{ items: Item[] }>('/items/summary', 'GET'),
    ]);
    clients.value = c.clients;
    clientNames.value = c.clients.map((x) => x.name);
    items.value = i.items;
    itemNames.value = i.items.map((x) => x.name);
    if (rows.value.length === 0 && !isDateRows.value) addRow();
    if (clientId.value) {
      const c = clients.value.find((x) => x.id === clientId.value);
      if (c) clientName.value = c.name;
    }
    if (isDateRows.value) {
      await loadDateRows();
    } else if (editId.value) {
      await loadEdit();
    }
  } catch (e) {
    uni.showToast({ title: (e as Error).message || '加载失败', icon: 'none' });
  }
});

/// 编辑模式预填：GET /sales/:id → 按 item_id+unit 匹配现有价格回填行
async function loadEdit() {
  try {
    const d = await request<{ client_id: string; happened_at: string; items: Array<Record<string, any>> }>(`/sales/${editId.value}`, 'GET');
    const c = clients.value.find((x) => x.id === d.client_id);
    if (c) { clientId.value = c.id; clientName.value = c.name; }
    date.value = String(d.happened_at || '').slice(0, 10);
    rows.value = [];
    for (const it of d.items) {
      const item = items.value.find((x) => x.id === it.item_id);
      const price = item?.prices.find((p) => p.unit === it.unit);
      // 商品已删/价格停用不跳过：行照常加载（名称用快照、priceId 空），保存走服务端快照直写
      rows.value.push({
        itemId: item ? item.id : String(it.item_id || ''),
        itemName: item ? item.name : String(it.item_name || ''),
        prices: item?.prices || [],
        priceId: price?.id ?? '', priceLabel: price ? `${price.unit}（¥${price.sale_price}·库存${price.stock ?? 0}）` : '',
        unit: String(it.unit || ''),
        quantity: String(it.quantity), salePrice: String(it.sale_price), cost: Number(it.cost_price) > 0 ? String(it.cost_price) : '', countQty: it.count_qty ? String(it.count_qty) : '',
        countUnit: String(item?.count_unit || ''),
        happenedAt: String(it.happened_at || '').slice(0, 10), note: String(it.note || ''),
        rowId: String(it.id || ''), orderId: editId.value || '',
      });
    }
    if (rows.value.length === 0) {
      rows.value = [];
      addRow();
    }
    // 整单备注 = 首行备注（后端 MIN(note) 聚合语义）
    const first = d.items?.[0];
    if (first && first.note) note.value = String(first.note);
  } catch (e) {
    uni.showToast({ title: (e as Error).message || '加载单据失败', icon: 'none' });
  }
}

function todayLocal(): string {
  const d = new Date();
  const p = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}`;
}

/// 复制上一笔出货单：读最近一单预填店铺/日期/明细（可修改后提交）
async function copyLast() {
  if (loading.value) return;
  loading.value = true;
  try {
    const d = await request<{ sales: Array<{ client_id: string; happened_at: string; items: Array<Record<string, any>> }> }>('/sales?limit=1', 'GET');
    const last = d.sales?.[0];
    if (!last) {
      uni.showToast({ title: '暂无历史出货单', icon: 'none' });
      return;
    }
    const c = clients.value.find((x) => x.id === last.client_id);
    if (c) { clientId.value = c.id; clientName.value = c.name; }
    date.value = String(last.happened_at || '').slice(0, 10);
    rows.value = [];
    for (const it of last.items || []) {
      const item = items.value.find((x) => x.id === it.item_id);
      const price = item?.prices.find((p) => p.unit === it.unit);
      if (!item || !price) continue;
      rows.value.push({
        itemId: item.id, itemName: item.name, prices: item.prices,
        priceId: price.id, priceLabel: `${price.unit}（¥${price.sale_price}·库存${price.stock ?? 0}）`, unit: price.unit,
        quantity: String(it.quantity), salePrice: String(it.sale_price), cost: Number(it.cost_price) > 0 ? String(it.cost_price) : '', countQty: it.count_qty ? String(it.count_qty) : '',
        countUnit: String(item.count_unit || ''),
        happenedAt: String(it.happened_at || '').slice(0, 10), note: String(it.note || ''),
        rowId: genRowId(), orderId: '',
      });
    }
    if (rows.value.length === 0) addRow();
    const first = last.items?.[0];
    if (first && first.note) note.value = String(first.note);
    uni.showToast({ title: '已复制上一笔，可修改后提交', icon: 'none' });
  } catch (e) {
    uni.showToast({ title: (e as Error).message || '复制失败', icon: 'none' });
  } finally {
    loading.value = false;
  }
}

function onClient(e: { detail: { value: number } }) {
  const c = clients.value[e.detail.value];
  if (c) { clientId.value = c.id; clientName.value = c.name; }
}

/// AI 记账三入口：拍照识别 / 文字记账 / 语音记账（后端 /ai/parse-*，返回商品草稿填行）
function aiMenu() {
  uni.showActionSheet({
    itemList: ['拍照识别单据', '文字记账', '语音记账'],
    success: (r) => {
      if (r.tapIndex === 0) aiPhoto();
      else if (r.tapIndex === 1) aiText();
      else aiVoice();
    },
    fail: () => {},
  });
}

/// 拍照识别：选图/拍照 → /ai/parse-photo（multipart photo）
function aiPhoto() {
  uni.chooseImage({
    count: 1,
    sizeType: ['compressed'],
    sourceType: ['camera', 'album'],
    success: async (res) => {
      const fp = res.tempFilePaths?.[0];
      if (!fp) return;
      aiBusy.value = true;
      aiTip.value = 'AI 识别中…';
      try {
        // 压缩：智谱对图片字节数有上限（真实照片 2-6MB 直接 1210"图片输入格式/解析错误"）
        let up = fp;
        try {
          const cp = await new Promise<{ tempFilePath: string }>((resolve, reject) => {
            uni.compressImage({ src: fp, quality: 80, success: resolve, fail: reject });
          });
          if (cp.tempFilePath) up = cp.tempFilePath;
        } catch (_) { /* H5 等平台不支持 compressImage → 原图 */ }
        const d = await uploadAi<{ items?: Array<Record<string, any>>; client?: string; date?: string }>(`/ai/parse-photo?purpose=sale`, 'photo', up);
        // AI 识别批次：记录本次填充的行 id（提交后逐行挂行级附件"批对批"，多页送货单各自对应）
        const rowIds = fillFromDrafts(d.items || [], String(d.client ?? ''), String(d.date ?? ''));
        if (rowIds.length > 0) pendingGroups.value.push({ fp, rowIds });
      } catch (e) {
        uni.showToast({ title: (e as Error).message || '识别失败', icon: 'none' });
      } finally {
        aiBusy.value = false;
      }
    },
  });
}

/// 文字记账：弹框一句话 → /ai/parse-text（JSON {text}）
function aiText() {
  uni.showModal({
    title: '文字记账（一句话描述出货）',
    editable: true,
    placeholderText: '例：白菜50斤 3元一斤，土豆30斤 2元一斤',
    success: async (r) => {
      const text = (r.content || '').trim();
      if (!r.confirm || !text) return;
      aiBusy.value = true;
      aiTip.value = 'AI 解析中…';
      try {
        const d = await request<{ items?: Array<Record<string, any>>; client?: string; date?: string }>(`/ai/parse-text?purpose=sale`, 'POST', { text });
        fillFromDrafts(d.items || [], String(d.client ?? ''), String(d.date ?? ''));;
      } catch (e) {
        uni.showToast({ title: (e as Error).message || '识别失败', icon: 'none' });
      } finally {
        aiBusy.value = false;
      }
    },
  });
}

/// 语音记账：录音 → /ai/parse-voice（multipart audio，语音转文字后解析）
function aiVoice() {
  uni.authorize({
    scope: 'scope.record',
    success: () => startVoiceRecord(),
    fail: () => uni.showToast({ title: '需要麦克风权限才能语音记账', icon: 'none' }),
  });
}
function startVoiceRecord() {
  const rec = uni.getRecorderManager();
  rec.onStart(() => {
    aiBusy.value = true;
    aiTip.value = '录音中…点「停止」结束';
  });
  rec.onStop(async (res) => {
    const fp = (res as { tempFilePath?: string }).tempFilePath;
    if (!fp) {
      aiBusy.value = false;
      uni.showToast({ title: '录音失败', icon: 'none' });
      return;
    }
    aiTip.value = 'AI 识别中…';
    try {
      const d = await uploadAi<{ text?: string; items?: Array<Record<string, any>>; client?: string; date?: string }>(`/ai/parse-voice?purpose=sale`, 'audio', fp);
      if (d.text) uni.showToast({ title: `语音识别：${d.text}`, icon: 'none', duration: 2500 });
      fillFromDrafts(d.items || [], String(d.client ?? ''), String(d.date ?? ''));;
    } catch (e) {
      uni.showToast({ title: (e as Error).message || '识别失败', icon: 'none' });
    } finally {
      aiBusy.value = false;
    }
  });
  rec.start({ format: 'mp3', duration: 60000 });
  uni.showModal({
    title: '正在录音',
    content: '开始说话描述出货，说完点「停止」',
    showCancel: false,
    confirmText: '停止',
    success: () => rec.stop(),
  });
}

/// AI 识别结果 → 匹配已有商品填行（拍照/文字/语音共用）。
/// 返回本次实际填充的商品行 id 列表（识别图按批次挂行=行级附件"批对批"；文字/语音无图可忽略返回值）
function fillFromDrafts(list: Array<Record<string, any>>, client = '', draftDate = ''): string[] {
  // 店铺回填（识别出的购货单位/客户名匹配店铺列表，对齐 App：匹配失败只提示不自动建）
  if (client) {
    const c = clients.value.find((x) => x.name === client || x.name.includes(client) || client.includes(x.name));
    if (c) { clientId.value = c.id; clientName.value = c.name; }
    else uni.showToast({ title: `识别到店铺「${client}」，店铺列表未找到`, icon: 'none' });
  }
  // 日期回填（识别出的单据日期 YYYY-MM-DD）
  if (draftDate && /^\d{4}-\d{2}-\d{2}$/.test(draftDate)) date.value = draftDate;
  if (!list || list.length === 0) {
    uni.showToast({ title: '未识别到商品，请手动填写', icon: 'none' });
    return [];
  }
  let filled = 0;
  let unmatched = 0;
  const rowIds: string[] = [];
  for (const raw of list) {
    const name = String(raw.name ?? '').trim();
    const qty = Number(raw.quantity) || 0;
    const price = Number(raw.price) || 0;
    const unit = String(raw.unit ?? '').trim();
    // 识别匹配商品：精确优先；无精确时仅当"识别名≥2字且包含候选恰好1个"才关联（防"肝"误联"牛肝菌"）
    let match = items.value.find((it) => it.name === name);
    if (!match && name.length >= 2) {
      const contains = items.value.filter((it) => it.name.includes(name) || name.includes(it.name));
      if (contains.length === 1) match = contains[0]; // 多候选=歧义，不猜
    }
    // 对齐 App 追加语义：仅初始单行空行时复用首行；否则一律顺延追加到末尾——
    // 找"第一个空行"会填进中间遗留空行（用户插入的空行），新批次顺序打乱
    let row = (rows.value.length === 1 && !rows.value[0].itemId && !rows.value[0].itemName)
        ? rows.value[0]
        : null;
    if (!row) {
      rows.value.push({ itemId: '', itemName: '', prices: [], priceId: '', priceLabel: '', unit: '', quantity: '', salePrice: '', countQty: '', countUnit: '', happenedAt: '', note: '', rowId: genRowId(), orderId: '', cost: '' });
      row = rows.value[rows.value.length - 1];
    }
    if (row.rowId) rowIds.push(row.rowId);
    if (match) {
      const pr = (unit ? match.prices.find((p) => p.unit === unit) : undefined) || match.prices[0];
      if (pr) {
        row.itemId = match.id;
        row.itemName = match.name;
        row.prices = match.prices;
        row.countUnit = String(match.count_unit || '');
        row.priceId = pr.id;
        row.unit = pr.unit;
        row.priceLabel = `${pr.unit}（¥${pr.sale_price}·库存${pr.stock ?? 0}）`;
        row.quantity = qty !== 0 ? String(qty) : '1';
        row.salePrice = price > 0 ? String(price) : String(pr.sale_price);
        filled++;
        continue;
      }
    }
    // 未匹配商品库（或单位无匹配）：名称/单位/数量/单价照填（是否入库由用户提交时决定，不自动建）
    unmatched++;
    row.itemId = '';
    row.itemName = name;
    row.unit = unit;
    row.quantity = qty > 0 ? String(qty) : '1';
    row.salePrice = price > 0 ? String(price) : '';
  }
  uni.showToast({ title: filled > 0 ? `已导入 ${filled} 项商品${unmatched > 0 ? `（${unmatched} 项不在商品库，名称已填入待确认）` : ''}，可修改后提交` : (unmatched > 0 ? `已填入 ${unmatched} 项商品名称（不在商品库），可修改后提交` : '识别结果未匹配到已有商品，请手动填写'), icon: 'none' });
  return rowIds;
}
function onDate(e: { detail: { value: string } }) {
  date.value = e.detail.value;
}

function addRow() {
  rows.value.push({ itemId: '', itemName: '', prices: [], priceId: '', priceLabel: '', unit: '', quantity: '', salePrice: '', countQty: '', countUnit: '', happenedAt: '', note: '', rowId: genRowId(), orderId: '', cost: '' });
}

/// 行上移/下移（对齐 App：批次内商品顺序直接挪位置，保存按数组序重排 sort）
function moveRow(i: number, delta: number) {
  const j = i + delta;
  if (j < 0 || j >= rows.value.length) return;
  const r = rows.value.splice(i, 1)[0];
  rows.value.splice(j, 0, r);
}

/// 在该行上方插入一行（补识别漏行/调整顺序与图片一致；对齐 App 行内插入）。
/// 弹「补录/新商品」二选一：补录=并入上方行原单（共享整单凭证），新商品=独立新单（附件单独挂）
function insertRow(i: number) {
  uni.showActionSheet({
    itemList: ['补录（并入上方原单）', '新商品（独立新单）'],
    success: (res) => {
      const row: Row = { itemId: '', itemName: '', prices: [], priceId: '', priceLabel: '', unit: '', quantity: '', salePrice: '', countQty: '', countUnit: '', happenedAt: '', note: '', rowId: `si${Date.now()}${Math.floor(Math.random() * 0x7fffffff)}`, orderId: '', cost: '' };
      // 补录：归入上方行原单（插入位置=提交位置，整单凭证挂原单时插入行同单可见）
      if (res.tapIndex === 0 && i > 0 && rows.value[i - 1].orderId) row.orderId = rows.value[i - 1].orderId;
      rows.value.splice(i, 0, row);
    },
  });
}

// ── 行级凭证附件（对齐 App 行头附件按钮：点击直接全屏查看器，可添加/下载/删除）──
const attach = ref<{ show: boolean; entity: string; id: string; list: Array<{ key: string }>; index: number; canEdit: boolean }>({
  show: false, entity: '', id: '', list: [], index: 0, canEdit: true,
});
// 安卓返回键/左滑返回：查看器开着先关查看器（对齐账本/进货历史根页行为）
onBackPress(() => {
  if (attach.value.show) {
    attach.value.show = false;
    return true;
  }
  return false;
});

/// 批量直编整单凭证：聚合该日全部原单的单据级附件（可添加/删除，挂第一张原单——对齐 App orderIds.first）
async function showBatchAttach() {
  const oids = Array.from(new Set(rows.value.map((r) => r.orderId).filter(Boolean)));
  attach.value = { show: true, entity: 'sale', id: oids[0] || '', list: [], index: 0, canEdit: true };
  const list: Array<{ key: string }> = [];
  for (const oid of oids) {
    try {
      const d = await getAttachments('sale', oid);
      list.push(...(d.attachments || []));
    } catch (_) {}
  }
  attach.value.list = list;
}

/// 行级凭证：单页模式回退本行所属单；批量直编聚合页内全部原单（识别图挂新单，
/// 提交回填后含新单 id=任意行行级可见——对齐 App dateRows 行级聚合）
function showRowAttach(row: Row) {
  if (!row.rowId) return;
  if (isDateRows.value) {
    const oids = Array.from(new Set(rows.value.map((r) => r.orderId).filter(Boolean)));
    showAttach('sale_item', row.rowId, 'sale', oids.join(','));
  } else {
    showAttach('sale_item', row.rowId, 'sale', row.orderId);
  }
}

async function showAttach(entity: string, id: string, fbEntity = '', fbIds = '') {
  attach.value = { show: true, entity, id, list: [], index: 0, canEdit: true };
  let list: Array<{ key: string }> = [];
  try {
    const d = await getAttachments(entity, id);
    list = d.attachments || [];
  } catch (e) {
    uni.showToast({ title: (e as Error).message || '加载凭证失败', icon: 'none' });
    return;
  }
  if (list.length === 0 && fbEntity && fbIds) {
    for (const fid of String(fbIds).split(',').filter(Boolean)) {
      try {
        const d = await getAttachments(fbEntity, fid);
        list.push(...(d.attachments || []));
      } catch (_) {}
    }
  }
  attach.value.list = list;
}

function closeAttach() {
  attach.value.show = false;
}

function onViewerChange(e: { detail: { current: number } }) {
  attach.value.index = e.detail.current;
}

function uploadAttach() {
  uni.chooseImage({
    count: 1,
    sourceType: ['camera', 'album'],
    success: async (res) => {
      const path = res.tempFilePaths?.[0];
      if (!path) return;
      try {
        const d = await uploadAttachment(attach.value.entity, attach.value.id, path);
        attach.value.list.push({ key: d.key });
        uni.showToast({ title: '已添加', icon: 'success' });
      } catch (e) {
        uni.showToast({ title: (e as Error).message || '上传失败', icon: 'none' });
      }
    },
  });
}

function downloadAttach() {
  const it = attach.value.list[attach.value.index];
  if (!it) return;
  uni.showLoading({ title: '下载中…' });
  uni.downloadFile({
    url: attachmentUrl(it.key),
    success(res) {
      if (res.statusCode !== 200) {
        uni.hideLoading();
        uni.showToast({ title: '下载失败', icon: 'none' });
        return;
      }
      uni.saveImageToPhotosAlbum({
        filePath: res.tempFilePath,
        success() {
          uni.hideLoading();
          uni.showToast({ title: '已保存到相册', icon: 'success' });
        },
        fail(e) {
          uni.hideLoading();
          uni.showToast({ title: e.errMsg?.includes('auth') ? '需要相册权限' : '保存失败', icon: 'none' });
        },
      });
    },
    fail() {
      uni.hideLoading();
      uni.showToast({ title: '下载失败', icon: 'none' });
    },
  });
}

async function removeAttach(key: string) {
  uni.showModal({
    title: '删除凭证',
    content: '确定删除这张凭证图片吗？',
    success: async (r) => {
      if (!r.confirm) return;
      try {
        await deleteAttachment(attach.value.entity, attach.value.id, key);
        const idx = attach.value.list.findIndex((a) => a.key === key);
        attach.value.list = attach.value.list.filter((a) => a.key !== key);
        if (idx >= 0 && attach.value.index >= idx && attach.value.index > 0) attach.value.index -= 1;
        uni.showToast({ title: '已删除', icon: 'success' });
      } catch (e) {
        uni.showToast({ title: (e as Error).message || '删除失败', icon: 'none' });
      }
    },
  });
}

/// 批量直编加载（对齐 App dateRows）：该日全部行平铺。行保留原行 id/原单 id：
/// 保存按原单分组 PATCH（items 带原 id 不换 id=行级附件不孤儿）；被删行=不提交即整体替换移除
async function loadDateRows() {
  try {
    const cq = clientId.value ? `&client_id=${clientId.value}` : '';
    const d = await request<{ sale_items?: Array<Record<string, any>>; sales?: Array<Record<string, any>> }>(
      `/sales?date_from=${date.value}&date_to=${date.value}&limit=1000${cq}`, 'GET');
    const itemRows = d.sale_items && d.sale_items.length > 0 ? d.sale_items : [];
    const salesNested = d.sales || [];
    // 无行级主结构 → 用整单嵌套 items 兜底（同 deley app：行级优先）
    let lines: Array<Record<string, any>> = itemRows;
    if (lines.length === 0) {
      lines = [];
      for (const s of salesNested) {
        for (const it of ((s.items as Array<Record<string, any>>) || [])) {
          lines.push({ ...it, sale_id: s.id, client_id: s.client_id, client_name: s.client_name, happened_at: it.happened_at || s.happened_at });
        }
      }
    }
    rows.value = [];
    for (const l of lines) {
      const rowId = String(l.id || '');
      const orderId = String(l.sale_id || '');
      const item = items.value.find((x) => x.id === String(l.item_id || ''));
      const unit = String(l.unit || '');
      const price = item?.prices.find((p) => p.unit === unit) || item?.prices[0];
      // 商品已删/停用 → 不跳过：行照常加载（名称用快照、priceId 空），保存走服务端快照直写
      rows.value.push({
        itemId: item ? item.id : String(l.item_id || ''),
        itemName: item ? item.name : String(l.item_name || ''),
        prices: item?.prices || [],
        priceId: price?.id ?? '', priceLabel: price ? `${price.unit}（¥${price.sale_price}·库存${price.stock ?? 0}）` : '', unit,
        quantity: String(l.quantity ?? ''), salePrice: String(l.sale_price ?? price?.sale_price ?? ''),
        cost: Number(l.cost_price) > 0 ? String(l.cost_price) : '',
        countQty: l.count_qty ? String(l.count_qty) : '', countUnit: String(item?.count_unit || ''),
        happenedAt: String(l.happened_at || '').slice(0, 10), note: String(l.note || ''),
        rowId, orderId,
      });
    }
    if (rows.value.length === 0) addRow();
    if (clientId.value) {
      const c = clients.value.find((x) => x.id === clientId.value);
      if (c) clientName.value = c.name;
    }
  } catch (e) {
    uni.showToast({ title: (e as Error).message || '加载当日记录失败', icon: 'none' });
  }
}

const skippedRef = ref(0); // dateRows 加载被跳过的商品行数（商品已删/停用）

/// 商品名输入联想：输入关键字实时过滤商品（包含匹配，最多 6 条）；点击候选立即选中
function onItemTyping(i: number, e: any) {
  const kw = (e.detail?.value || '').trim();
  if (!kw) {
    suggest.value = null;
    return;
  }
  suggest.value = { i, list: items.value.filter((x) => x.name.includes(kw)).slice(0, 6) };
}

/// 点击联想候选：关联商品并带出默认单位/价格（对齐 App 联想选择）
function pickSuggest(i: number, item: Item) {
  const row = rows.value[i];
  if (!row) return;
  lastPickAt = Date.now();
  row.itemId = item.id;
  row.itemName = item.name;
  row.prices = item.prices;
  const pr = item.prices.find((p) => p.unit === (row.unit || '')) || item.prices[0];
  if (pr) {
    row.priceId = pr.id;
    row.unit = pr.unit;
    row.priceLabel = `${pr.unit}（¥${pr.sale_price}·库存${pr.stock ?? 0}）`;
    if (!row.salePrice) row.salePrice = String(pr.sale_price);
  }
  suggest.value = null;
  applyCostByOrder(row);
}

let lastPickAt = 0; // 联想候选选中时间戳：紧随其后的失焦不重匹配（微信键盘收起 blur 可能先于点击触发）

/// 商品名输入失焦：精确匹配到已有商品 → 关联并带出默认单位/价格（不覆盖已手填价格）；
/// 未匹配=自定义新商品名（itemId 留空，提交时可入库，对齐 App 名称输入关联）
async function onItemInput(i: number) {
  if (Date.now() - lastPickAt < 500) return; // 候选刚点选（touchstart 已填值），跳过失焦重匹配
  suggest.value = null; // 失焦收起联想
  const row = rows.value[i];
  const name = (row.itemName || '').trim();
  const match = items.value.find((x) => x.name === name);
  if (!match) return;
  row.itemId = match.id;
  row.prices = match.prices;
  row.itemName = match.name;
  if (!row.priceId) {
    const pr = match.prices.find((p) => p.unit === (row.unit || '')) || match.prices[0];
    if (pr) {
      row.priceId = pr.id;
      row.unit = pr.unit;
      row.priceLabel = `${pr.unit}（¥${pr.sale_price}·库存${pr.stock ?? 0}）`;
      if (!row.salePrice) row.salePrice = String(pr.sale_price);
    }
  }
  // 店铺最近价/等级价：不同店铺单价不同——带出该店铺最近一次该商品的单位/单价（覆盖默认；
  // 无最近成交 → 服务端按店铺价格组返回等级价；无则静默走商品库价）
  if (clientId.value && !row.salePrice) {
    try {
      const d = await request<{ unit?: string; sale_price?: number | null; from_group?: boolean }>(`/sales/last-price?client_id=${clientId.value}&item_id=${match.id}`);
      if (d && d.unit && Number(d.sale_price) > 0) {
        const p2 = match.prices.find((p) => p.unit === d.unit) || match.prices[0];
        row.priceId = p2 ? p2.id : '';
        row.unit = d.unit;
        row.priceLabel = d.from_group
            ? `${d.unit}（¥${d.sale_price}·店铺等级价）`
            : `${d.unit}（¥${d.sale_price}·店铺最近价）`;
        row.salePrice = String(d.sale_price);
      }
    } catch (_) {}
  }
  applyCostByOrder(row);
}

/// 单位输入失焦：匹配到该商品的价格组合 → 带出价格；自定义单位（商品无此单位）=价格手动填（对齐 App）
function onUnitBlur(i: number) {
  const row = rows.value[i];
  row.unit = (row.unit || '').trim();
  if (!row.unit) { row.priceLabel = ''; return; }
  const item = items.value.find((x) => x.id === row.itemId);
  const price = item?.prices.find((p) => p.unit === row.unit);
  if (price) {
    row.priceId = price.id;
    row.priceLabel = `${price.unit}（¥${price.sale_price}·库存${price.stock ?? 0}）`;
    if (!row.salePrice) row.salePrice = String(price.sale_price);
  } else {
    row.priceId = ''; // 自定义单位：价格手动填
    row.priceLabel = `单位 ${row.unit}（自定义，价格请手动填写）`;
  }
  applyCostByOrder(row);
}

// ── 进价自动带出顺序（对齐 App：进价留空按配置顺序取第一个有效值；小程序无本地流水，
//    recent 来源暂跳过，group/item 取商品价格行进价）────────────────────────────
const COST_ORDER_KEY = 'costSourceOrder';
const COST_LABEL: Record<string, string> = {
  recent_txn: '最近本店交易成本',
  recent_purchase: '最近一次进货价',
  group: '价格组（同单位）进价',
  item: '商品库默认进价',
};
const COST_IDS = ['recent_txn', 'recent_purchase', 'group', 'item'];
const costDlg = ref(false);
const costOrderEdit = ref<string[]>([]);

function costOrder(): string[] {
  const raw = uni.getStorageSync(COST_ORDER_KEY) as string[] | '';
  if (Array.isArray(raw) && raw.length && raw.every((x) => COST_IDS.includes(x))) return raw;
  return [...COST_IDS];
}

function showCostOrderDlg() {
  costOrderEdit.value = [...costOrder()];
  costDlg.value = true;
}

function moveCost(i: number, dir: number) {
  const j = i + dir;
  if (j < 0 || j >= costOrderEdit.value.length) return;
  const t = costOrderEdit.value[i];
  costOrderEdit.value[i] = costOrderEdit.value[j];
  costOrderEdit.value[j] = t;
}

function saveCostOrder() {
  uni.setStorageSync(COST_ORDER_KEY, costOrderEdit.value);
  costDlg.value = false;
  uni.showToast({ title: '进价带出顺序已保存', icon: 'none' });
}

function applyCostByOrder(row: Row) {
  if (row.cost && Number(row.cost) > 0) return;
  if (!row.itemId) return;
  for (const src of costOrder()) {
    let v = 0;
    if (src === 'group') {
      const p = (row.prices || []).find((p2: any) => p2.unit === (row.unit || '')) || (row.prices || [])[0];
      v = Number((p as any)?.purchase_price) || 0;
    } else if (src === 'item') {
      const p = (row.prices || [])[0];
      v = Number((p as any)?.purchase_price) || 0;
    }
    if (v > 0) {
      row.cost = Number.isInteger(v) ? String(v) : String(v);
      return;
    }
  }
}

/// 手动添加凭证：选图暂存，提交成功随单上传（对齐 App「整单凭证」）
function pickVoucher() {
  uni.chooseImage({
    count: 1,
    sizeType: ['compressed'],
    sourceType: ['camera', 'album'],
    success: (res) => {
      const fp = res.tempFilePaths?.[0];
      if (!fp) return;
      pendingPhoto.value = fp;
      uni.showToast({ title: '凭证已选，提交后上传', icon: 'none' });
    },
  });
}

/// 新商品入库：识别/手输未匹配商品库的名称，提交时弹窗让用户决定是否加入商品库（不静默丢弃）。
/// 弹窗带两级分类选择（对齐 App：一级分类 → 二级分类），不再硬编码无分类（修"items 页分类空白"）。
async function ensureNewItems(): Promise<boolean> {
  // 提交前兜底匹配：行名与库中商品全等（trim）→ 自动关联（防"已存在商品显示新增"→重复入库）；
  // 命中只关联不覆盖行内数量/价格；真不在库的才进下方新增弹窗
  for (const r of rows.value) {
    if (r.itemId || !r.itemName?.trim()) continue;
    const hit = items.value.find((x) => x.name === r.itemName.trim());
    if (!hit) continue;
    const pr = hit.prices.find((p) => p.unit === r.unit) || hit.prices[0];
    r.itemId = hit.id;
    r.priceId = pr?.id ?? '';
    r.prices = hit.prices;
    r.itemName = hit.name;
    if (pr && !r.unit) r.unit = pr.unit;
  }
  const newNames = [
    ...new Set(
      rows.value.filter((r) => r.itemName?.trim() && !r.itemId).map((r) => r.itemName.trim()),
    ),
  ];
  if (newNames.length === 0) return true;
  const me = await request<{ user?: { role?: string } }>('/auth/me', 'GET').catch(() => null);
  if (me?.user?.role === 'staff') {
    uni.showToast({ title: `「${newNames.join('、')}」不在商品库，请让老板先添加`, icon: 'none' });
    return false;
  }
  // 加载商品分类目录（两级；失败不阻塞，未分类也可入库）
  try {
    const d = await request<{ categories: Array<{ id: string; name: string; parent_id?: string }> }>('/categories?type=item', 'GET');
    newCats.value = (d.categories || []).filter((c) => c.name && c.name.trim());
  } catch (_) {
    newCats.value = [];
  }
  newTopIdx.value = 0;
  newSubIdx.value = 0;
  newPending.value = newNames;
  newItemDlg.value = true;
  return await new Promise<boolean>((resolve) => { newItemResolve = resolve; });
}

/// 弹窗"加入商品库"：按所选一级/二级分类创建商品（category=名称快照、category_id=id 关联）
async function doCreateNewItems() {
  const top = newTopList.value[newTopIdx.value - 1];
  const sub = newSubList.value[newSubIdx.value - 1];
  const catId = sub?.id || top?.id || '';
  const catName = sub?.name || top?.name || '';
  try {
    const created = new Map<string, string>();
    for (const r of rows.value) {
      const name = r.itemName?.trim();
      if (!name || r.itemId) continue;
      let id = created.get(name);
      if (!id) {
        const d = await request<{ id: string; prices?: unknown[] | string[] }>('/items', 'POST', {
          name,
          category: catName,
          category_id: catId,
          prices: [{ unit: r.unit || '件', purchase_price: 0, sale_price: Number(r.salePrice) || 0 }],
        });
        id = d.id;
        created.set(name, id);
        const pid = (d.prices as string[] | undefined)?.[0] || ((d.prices as unknown[] | undefined) as Array<{ id: string }> | undefined)?.[0]?.id || '';
        r.itemId = id;
        r.priceId = pid as string;
        // 新商品加入本页下拉缓存（数量/单价保持，后续仍可改）
        items.value.push({ id, name, prices: [{ id: pid as string, unit: r.unit || '件', sale_price: Number(r.salePrice) || 0, purchase_price: 0 }] });
        itemNames.value.push(name);
      } else {
        // 同名称多行：复用已建商品（防两个同名商品），保留行内数量/价格
        const hit = items.value.find((x) => x.id === id);
        r.itemId = id;
        r.priceId = hit?.prices.find((p) => p.unit === r.unit)?.id ?? hit?.prices[0]?.id ?? '';
        r.prices = hit?.prices || [];
      }
    }
    newItemDlg.value = false;
    newItemResolve(true);
  } catch (e) {
    uni.showToast({ title: (e as Error).message || '创建商品失败', icon: 'none' });
    newItemResolve(false);
  }
}

/// AI 识别批次图提交后上传：逐组挂单据级一份（sale/{savedId}，全商品行共享可见——
/// 对齐 App/Web 与"单据级一份"定稿；多页扫描多次识别=同单多张图，行级/整单查看器均可见；失败不阻断）
async function uploadPendingGroups(savedId: string) {
  for (const g of pendingGroups.value) {
    if (!savedId) continue;
    try { await uploadAttachment('sale', savedId, g.fp); } catch (_) {}
  }
  pendingGroups.value = [];
}

async function submit() {
  if (!clientId.value) return uni.showToast({ title: '请选择饭店', icon: 'none' });
  if (!(await ensureNewItems())) return;
  const valid = rows.value.filter((r) => r.itemId && Number(r.quantity) !== 0);
  if (valid.length === 0) return uni.showToast({ title: '请填写完整的商品明细', icon: 'none' });
  // 库存不足软提醒（不拦截，可强交——对齐 App；退货行不加库存，跳过）
  const low = valid
    .map((r) => {
      if (Number(r.quantity) < 0) return '';
      const price = r.prices.find((p) => p.id === r.priceId);
      const stock = price ? Number((price as any).stock || 0) : 0;
      return stock > 0 && Number(r.quantity) > stock ? `${r.itemName}（${r.quantity} > 库存 $stock${r.unit}）` : '';
    })
    .filter(Boolean);
  if (low.length > 0) uni.showToast({ title: `库存不足提醒：${low.slice(0, 2).join('；')}`, icon: 'none', duration: 2500 });
  saving.value = true;
  try {
    if (isDateRows.value) {
      // 批量直编（对齐 App dateRows）：按原单分组 PATCH（各组保留原单号，只提交组内行；
      // items 带原行 id 不换 id=行级附件不孤儿）；不传 client_id（防串改店铺）与整单 note（防清空）
      const byOrder = new Map<string, Array<Row>>();
      for (const r of valid) {
        const oid = r.orderId || '';
        if (!oid) continue;
        const list = byOrder.get(oid);
        if (list) list.push(r);
        else byOrder.set(oid, [r]);
      }
      // 原行 id 集合：被删除的行（不在提交列表）→ 行级 DELETE
      const submittedIds = new Set(valid.map((r) => r.rowId).filter(Boolean));
      const origIds = new Set<string>();
      for (const oid of byOrder.keys()) {
        const d = await request<{ sale_items?: Array<Record<string, any>>; sales?: Array<Record<string, any>> }>(`/sales/${oid}`, 'GET');
        const lines = ((d.sale_items?.length ?? 0) > 0 ? d.sale_items : (d.sales?.[0]?.items || [])) as Array<Record<string, any>>;
        for (const l of lines) {
          const lid = String(l.id || '');
          if (lid) origIds.add(lid);
        }
      }
      // 全局 sort 索引：按 valid 全量顺序连续递增（不是每组从 0 重计）——
      // 否则同一天多单时每单 sort 都 0,1,2…，账本按"订单 id→sort"排会交错（用户"3号4号批次乱"根因）。
      // 批次序=订单创建序，批内=全量录入序（识别/扫描实际顺序）；与 App _submit 同口径。
      const globalSort = new Map<string, number>();
      valid.forEach((r, gi) => { if (r.rowId) globalSort.set(r.rowId, gi); });
      for (const [oid, rowList] of byOrder.entries()) {
        await request(`/sales/${oid}`, 'PATCH', {
          happened_at: date.value,
          items: rowList.map((r) => ({
            id: r.rowId || undefined, // 保留原行 id（服务端重建不换 id，行级附件不孤儿化）
            price_id: r.priceId,
            item_id: r.itemId, // 快照行（商品已删/停用）price_id 空时服务端按行内值直写
            unit: r.unit,
            quantity: Number(r.quantity),
            count_qty: countQtyOf(r),
            sale_price: Number(r.salePrice) || 0,
            ...(Number(r.cost) > 0 ? { cost_price: Number(r.cost) } : {}),
            happened_at: r.happenedAt || date.value,
            note: r.note || '',
            sort: r.rowId ? (globalSort.get(r.rowId) ?? 0) : 0, // 全局录入序
          })),
        });
      }
      // 新行（无原单）：独立成一单 POST（库存/统计随行落库，与 App 新建语义一致）
      const newRows = valid.filter((r) => !r.orderId);
      let newOrderId = '';
      if (newRows.length > 0) {
        const d = await request<{ id: string }>('/sales', 'POST', {
          client_id: clientId.value,
          happened_at: date.value,
          note: note.value.trim(),
          items: newRows.map((r) => ({ id: r.rowId || undefined, price_id: r.priceId, item_id: r.itemId, unit: r.unit, quantity: Number(r.quantity), count_qty: countQtyOf(r), sale_price: Number(r.salePrice) || 0, ...(Number(r.cost) > 0 ? { cost_price: Number(r.cost) } : {}), happened_at: r.happenedAt || date.value, note: r.note || '', sort: r.rowId ? (globalSort.get(r.rowId) ?? 0) : 0 })),
        });
        newOrderId = d.id;
        for (const r of newRows) r.orderId = newOrderId; // 回填：行级凭证回退单据级查询命中
      }
      // AI 识别批次图随该日保存逐组上传单据级（挂新单/首原单；失败不阻断）
      await uploadPendingGroups(newOrderId || [...byOrder.keys()][0] || '');
      // 被删行（原行在库但本次未提交）→ 行级 DELETE（DELETE /sales/items/:id 自动清空无行单据）
      for (const lid of origIds) {
        if (!submittedIds.has(lid)) {
          try { await request(`/sales/items/${lid}`, 'DELETE'); } catch (_) {}
        }
      }
      uni.showToast({ title: '已保存该日全部修改', icon: 'success' });
      await new Promise((r) => setTimeout(r, 300));
      uni.navigateBack();
      return;
    }
    const body = {
      client_id: clientId.value,
      happened_at: date.value,
      note: note.value.trim(),
      items: valid.map((r) => ({ price_id: r.priceId, item_id: r.itemId, unit: r.unit, quantity: Number(r.quantity), count_qty: countQtyOf(r), sale_price: Number(r.salePrice) || 0, ...(Number(r.cost) > 0 ? { cost_price: Number(r.cost) } : {}), happened_at: r.happenedAt || date.value, note: r.note || note.value.trim() })),
    };
    let savedId = editId.value;
    if (editId.value) {
      await request(`/sales/${editId.value}`, 'PATCH', body);
      uni.showToast({ title: '已保存修改', icon: 'success' });
    } else {
      const d = await request<{ id: string }>('/sales', 'POST', body);
      savedId = d.id;
      uni.showToast({ title: `已提交 ¥${fmtAmount(grossTotal.value)}${returnTotal.value < 0 ? `（退货 -¥${fmtAmount(-returnTotal.value)}）` : ''}`, icon: 'success' });
      rows.value = [];
      addRow();
    }
    // 识别原图/手动凭证随单上传（手动凭证=单据级 sale/{savedId}；失败不阻断提交，可稍后在账本补传）
    if (pendingPhoto.value && savedId) {
      try {
        await uploadAttachment('sale', savedId, pendingPhoto.value);
        pendingPhoto.value = '';
      } catch (_) {}
    }
    // AI 识别批次图：逐组挂单据级一份（sale/{savedId}，全行可见；失败不阻断提交）
    await uploadPendingGroups(savedId);
  } catch (e) {
    uni.showToast({ title: (e as Error).message || '提交失败', icon: 'none' });
  } finally {
    saving.value = false;
  }
}
</script>

<style>
.bg-pattern { position: absolute; left: 0; top: 0; width: 100%; height: 100%; z-index: -1; opacity: 0.9; pointer-events: none; }
.page { min-height: 100vh;  background: var(--page-bg); }
.head-row { display: flex; gap: 12rpx; align-items: flex-start; margin-bottom: 16rpx; }
.head-row .field { flex: 1; background: var(--card-bg); border-radius: 12rpx; padding: 24rpx; }
/* 批量直编头部：单卡片内 店铺/批量日期/整单凭证/AI 操作 分层（对齐 App _infoCard） */
.info-card { background: var(--card-bg); border-radius: 16rpx; border: var(--card-border); padding: 6rpx 24rpx; margin-bottom: 12rpx; }
.info-field { display: flex; padding: 20rpx 0; border-bottom: 1rpx solid var(--divider); }
.info-field:last-of-type { border-bottom: none; }
.info-card .field-inner { display: flex; justify-content: space-between; align-items: center; width: 100%; }
.info-card .label { flex-shrink: 0; margin-right: 16rpx; }
.info-card .value { flex: 1; text-align: right; }
.voucher-tile { display: flex; align-items: center; gap: 16rpx; padding: 18rpx 0; border-top: 1rpx solid var(--divider); }
.v-ic { width: 64rpx; height: 64rpx; border-radius: 14rpx; background: var(--primary-soft); color: var(--primary); display: flex; align-items: center; justify-content: center; flex-shrink: 0; }
.v-ic .mi { font-size: 32rpx; }
.v-main { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 4rpx; }
.v-tx { font-size: 28rpx; font-weight: 600; color: var(--text-main); }
.v-sub { font-size: 22rpx; color: var(--text-sub); }
.v-arrow { font-size: 32rpx; color: var(--text-sub); flex-shrink: 0; }
.ops-row { padding: 16rpx 0 20rpx; border-top: 1rpx solid var(--divider); }
.head-ops { display: flex; gap: 12rpx; align-items: center; }
.head-row .field-inner { flex-direction: column; align-items: flex-start; gap: 6rpx; }
/* 操作图标按钮（对齐 App AppBar IconButton：复制=copy_all、AI=auto_awesome，圆形主色底） */
.ic-btn { flex-shrink: 0; width: 88rpx; height: 88rpx; display: flex; align-items: center; justify-content: center; background: var(--primary-soft); color: var(--primary); border-radius: 50%; }
.ic-btn .mi { font-size: 40rpx; }
.ic-btn.ai { background: var(--violet-bg); color: #7c4dff; }
.ic-btn.disabled { opacity: 0.5; }
.batch-hint { flex-shrink: 0; align-self: center; background: var(--violet-bg); color: #7c4dff; border-radius: 12rpx; font-size: 24rpx; padding: 12rpx 20rpx; display: block; margin: 0 0 12rpx 8rpx; }
.ai-tip { background: var(--violet-bg); color: #7c4dff; border-radius: 12rpx; padding: 16rpx 24rpx; margin-bottom: 16rpx; font-size: 26rpx; }
.field { background: var(--card-bg); border-radius: 12rpx; padding: 24rpx; margin-bottom: 16rpx; }
.field-inner { display: flex; justify-content: space-between; }
.label { color: var(--text-sub); }
.value { color: var(--text-main); }
.placeholder { color: var(--text-sub); }
.row {
  background: var(--card-bg); border-radius: 12rpx; padding: 16rpx; margin-bottom: 12rpx;
}
/* 行卡片（对齐 App sale_page _buildRow：商品名/单位/行日期/数量售价分行，不再一行挤） */
.row-card { background: var(--card-bg); border-radius: 16rpx; padding: 18rpx 20rpx; margin-bottom: 14rpx; }
.head-row { display: flex; align-items: center; gap: 12rpx; }
.idx { width: 44rpx; height: 44rpx; border-radius: 12rpx; background: var(--primary-soft); color: var(--primary); font-size: 24rpx; font-weight: bold; display: flex; align-items: center; justify-content: center; flex-shrink: 0; }
.goods-field { flex: 1; min-width: 0; background: var(--input-bg); border-radius: 10rpx; padding: 16rpx 18rpx; font-size: 28rpx; }
.sug-list { margin: 0 0 12rpx 8rpx; border: 2rpx solid var(--divider); border-radius: 12rpx; overflow: hidden; background: var(--card-bg); }
.sug-item { display: flex; align-items: center; justify-content: space-between; gap: 12rpx; padding: 18rpx 20rpx; border-bottom: 1rpx solid var(--divider); }
.sug-item:last-child { border-bottom: none; }
.sug-name { font-size: 26rpx; color: var(--text-main); }
.sug-cat { font-size: 22rpx; color: var(--text-sub); }
.goods-field.ph { color: var(--text-sub); }
.ret-btn { flex: none; margin-left: 8rpx; padding: 6rpx 12rpx; border-radius: 8rpx; font-size: 22rpx; font-weight: 600; color: var(--text-sub); background: var(--input-bg); }
.ret-btn.on { color: #fff; background: #f56c6c; }
.att-btn { color: #409EFF; padding: 6rpx; font-size: 34rpx; }
/* 行上移/下移（对齐 App IconButton：主色小图标；边界行置灰不可点） */
.mv { color: var(--primary); font-size: 34rpx; padding: 6rpx; flex-shrink: 0; line-height: 1; }
.mv.off { color: var(--text-sub); opacity: 0.35; }
.mv-row { display: flex; align-items: center; margin-top: 10rpx; }
.mv-tx { font-size: 22rpx; color: var(--text-sub); margin-left: 8rpx; }
.unit-field { margin-top: 12rpx; width: 100%; box-sizing: border-box; background: var(--input-bg); border-radius: 10rpx; padding: 14rpx 18rpx; font-size: 26rpx; }
.unit-field.ph { color: var(--text-sub); }
.price-hint { margin-top: 8rpx; font-size: 22rpx; color: var(--primary); }
.price-hint.ph { color: var(--text-sub); }
.batch-voucher { flex-shrink: 0; display: flex; align-items: center; gap: 6rpx; background: var(--card-bg); color: var(--primary); border: 1rpx solid var(--primary); border-radius: 12rpx; font-size: 24rpx; padding: 16rpx 20rpx; }
.date-pick { margin-top: 12rpx; }
.row-date { background: var(--input-bg); border-radius: 10rpx; padding: 12rpx 16rpx; font-size: 24rpx; color: var(--primary); }
.num-row { display: flex; gap: 12rpx; margin-top: 12rpx; }
.num-col { flex: 1; min-width: 0; }
.num-label { display: block; font-size: 22rpx; color: var(--text-sub); margin-bottom: 6rpx; }
.num { flex: 1; background: var(--input-bg); border-radius: 10rpx; padding: 14rpx; font-size: 26rpx; text-align: center; width: 100%; box-sizing: border-box; }
.num.count { margin-top: 12rpx; }
.amt-line { display: flex; justify-content: space-between; align-items: center; margin-top: 10rpx; font-size: 24rpx; color: var(--text-sub); }
.amt { font-size: 30rpx; font-weight: bold; color: #f56c6c; }
.row-note { background: var(--input-bg); border-radius: 8rpx; padding: 10rpx 14rpx; font-size: 22rpx; margin-top: 10rpx; width: 100%; box-sizing: border-box; }
/* 行上方插入条（对齐 App：细线+居中「在此上方插入」，不占行头宽度） */
.ins-bar { display: flex; align-items: center; gap: 16rpx; padding: 8rpx 16rpx; }
.ins-line { flex: 1; height: 1rpx; background: var(--divider); }
.ins-tx { font-size: 22rpx; color: var(--primary); }
/* 进价带出顺序弹层（对齐 App：上移/下移调整来源顺序；存本机，两端各自存储） */
.cost-row { display: flex; align-items: center; padding: 12rpx 0; }
.cost-idx { width: 52rpx; color: var(--text-sub, #888); font-size: 26rpx; }
.cost-name { flex: 1; font-size: 28rpx; color: var(--text, #222); }
.cost-ops { display: flex; gap: 12rpx; }
.cost-op { width: 52rpx; height: 52rpx; line-height: 50rpx; text-align: center; border: 1rpx solid var(--divider, #ddd); border-radius: 8rpx; font-size: 28rpx; color: var(--primary); }
.cost-op.off { opacity: 0.3; }
.ic-txt { color: var(--primary); line-height: 1; }
.ipt-note { background: var(--input-bg); border-radius: 12rpx; padding: 18rpx 20rpx; margin-bottom: 16rpx; font-size: 26rpx; }
.del { color: #f56c6c; font-size: 36rpx; padding: 8rpx; flex-shrink: 0; line-height: 1; }
/* 全屏凭证查看器（对齐 App attachment_viewer） */
.viewer { position: fixed; left: 0; right: 0; top: 0; bottom: 0; background: #000; display: flex; flex-direction: column; z-index: 200; }
.viewer-swiper { flex: 1; width: 100%; }
.viewer-img { width: 100%; height: 100%; }
.viewer-top { position: absolute; left: 0; right: 0; top: 0; display: flex; align-items: center; justify-content: space-between; padding: 24rpx 28rpx; background: linear-gradient(rgba(0,0,0,0.5), transparent); box-sizing: border-box; }
.viewer-close { color: #fff; font-size: 40rpx; line-height: 1; padding: 8rpx; }
.viewer-count { color: rgba(255,255,255,0.85); font-size: 26rpx; }
.viewer-ops { display: flex; gap: 28rpx; }
.viewer-op { color: #fff; font-size: 28rpx; background: rgba(255,255,255,0.18); border-radius: 28rpx; padding: 10rpx 26rpx; }
.viewer-op-del { color: #ff6d6d; }
.viewer-empty { flex: 1; display: flex; align-items: center; justify-content: center; }
.viewer-empty-tx { color: rgba(255,255,255,0.7); font-size: 28rpx; }
.footer { display: flex; align-items: center; gap: 16rpx; margin: 0; }
/* 底部固定悬浮栏（对齐 App 固定栏）：页面留白避免内容被栏遮挡 */
.bottom-bar { position: fixed; left: 0; right: 0; bottom: 0; padding: 16rpx 24rpx 20rpx; background: var(--page-bg); border-top: 1rpx solid var(--divider); z-index: 20; }
.page { padding-bottom: 220rpx; }
.btn-add { font-size: 26rpx; padding: 0 16rpx; height: 72rpx; line-height: 72rpx; flex-shrink: 0; }
.btn-voucher { font-size: 24rpx; background: var(--card-bg); color: var(--primary); border: 1rpx solid var(--primary); border-radius: 12rpx; padding: 0 16rpx; height: 72rpx; line-height: 72rpx; flex-shrink: 0; }
.total-wrap { flex: 1; text-align: right; }
.total { font-size: 28rpx; }
.total-num { color: #f56c6c; font-weight: bold; font-size: 34rpx; }
.total-ret { display: block; margin-top: 2rpx; color: #f59e0b; font-size: 20rpx; font-weight: 600; }
.btn-submit { flex-shrink: 0; background: var(--primary); color: #fff; border-radius: 12rpx; font-size: 30rpx; height: 80rpx; line-height: 80rpx; padding: 0 32rpx; }
/* 新商品入库弹窗（对齐其他页 mask/sheet 弹层） */
.mask { position: fixed; left: 0; top: 0; right: 0; bottom: 0; background: rgba(0,0,0,0.45); z-index: 100; display: flex; align-items: center; justify-content: center; }
.sheet { width: 84%; background: var(--card-bg); border: var(--card-border); border-radius: 20rpx; padding: 28rpx 24rpx; }
.s-title { display: block; font-size: 32rpx; font-weight: 600; color: var(--text-main); margin-bottom: 12rpx; }
.s-sub { display: block; font-size: 26rpx; color: var(--text-sub); margin-bottom: 20rpx; }
.pk { background: var(--input-bg); border-radius: 12rpx; padding: 20rpx; margin-bottom: 16rpx; }
.pk-inner { display: flex; justify-content: space-between; align-items: center; }
.dlg-ops { display: flex; justify-content: flex-end; gap: 20rpx; margin-top: 12rpx; }
.btn-cancel { background: var(--card-bg); color: var(--text-sub); border: 1rpx solid var(--divider); border-radius: 12rpx; font-size: 28rpx; padding: 0 28rpx; height: 80rpx; line-height: 80rpx; }
.btn-ok { background: var(--primary); color: #fff; border-radius: 12rpx; font-size: 28rpx; padding: 0 28rpx; height: 80rpx; line-height: 80rpx; }
</style>