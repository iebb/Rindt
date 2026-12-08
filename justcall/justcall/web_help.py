"""Usage instructions for the Jochen website and Rindt app."""


USAGE_GUIDE = """
<section class="page-intro"><h1>使用帮助</h1></section>
<div class="settings guide">
  <section class="card"><h2>服务器已有账户：用 Jochen 登录</h2>
    <ol>
      <li>在<a href="/accounts">账户</a>页确认已有自己的号码。</li>
      <li>打开<a href="/mobile">iOS 接入</a>，勾选「允许 iOS Rindt 连接」并保存。</li>
      <li>在 iOS Rindt 登录页选择「使用 Jochen 登录」，填写 HTTPS 服务器地址，点击「获取设备令牌」。复制 App 令牌到网页的 iOS 接入页，勾选关联号码，再回到 App 连接。</li>
      <li>允许通知权限。账户会自动载入，无需再次用验证码登录。</li>
    </ol>
    <p>网页密码用于登录本网页；每台手机有独立的设备令牌，只能访问关联的号码。可在 iOS 接入页撤销单台设备。</p>
  </section>
  <section class="card"><h2>手机已有账户：同步到 Jochen</h2>
    <ol>
      <li>在 Rindt 的账户页打开「Jochen 服务器」，填写地址并获取设备令牌，在网页关联设备后连接。</li>
      <li>确认「待同步账户」中的号码，点击「上传账户并连接」。已连接的手机点击「同步到 Jochen」。</li>
      <li>完成后在网页<a href="/accounts">账户</a>页查看号码。</li>
    </ol>
    <p>同步会更新同一号码的登录凭据，并保留服务器上的其他号码。服务器已有要使用的账户时，也可以直接选择「使用 Jochen 登录」。</p>
    <p>需要手动导入时，在 Rindt 账户页点击「导出」，然后将剪贴板内容粘贴到网页账户页的 JSON 输入框，选择「合并并更新」并导入。</p>
  </section>
  <section class="card"><h2>选择通知与通话方式</h2>
    <ul>
      <li>在<a href="/">设置</a>的「默认来电接听方式」中选择「iOS Rindt 接听」或「Telegram 接听」，也可以选择「不转接来电」。</li>
      <li>Telegram 接听与 iOS Rindt 接听只能选择一个。Bark 来电提醒可以单独开启，也可以与所选接听方式一起使用。</li>
      <li>每个号码可在<a href="/accounts">账户</a>页单独选择来电接听方式；「沿用默认」使用设置页中的选择。</li>
      <li>账户页决定来电去向；App 和网页<a href="/mobile">iOS 接入</a>的设备设置决定哪些 iPhone 响铃。只有选择 iOS Rindt 的号码显示设备开关，短信和主动拨号不受影响。</li>
      <li>Telegram 和 Bark 短信通知可分别勾选。连接 Jochen 的 Rindt 仍会接收短信。</li>
      <li>使用 Telegram 用户接收通知或通话时，先保存 Telegram 信息，再点击「登录 Telegram 用户」完成验证。</li>
      <li>使用 Bark 时填写其服务器地址和设备密钥，可以先发送测试通知，再保存设置。</li>
    </ul>
    <p>在 Rindt 接收后台来电，还需打开「Jochen 服务器」中的「系统来电（CallKit）」。第一次拨打或接听时允许麦克风权限。</p>
    <p>通知权限被拒绝后，在 App 的「Jochen 服务器」页面点「去设置」重新开启。关闭系统来电后，可在 App 前台接听；短信通知仍可使用。</p>
    <p>Jochen 在线时，来电按账户设置转接。Rindt 主动拨号时会先接管该号码，手机负责连接、信令和语音。也可以在拨号页先点「接管通话」，准备好后有两分钟可直接拨号。</p>
    <p>通话期间不计时，挂断后重新保留两分钟。临时接管期间，该号码的新来电由这台手机接听；其他号码的接听方式不变。空闲退出到后台会主动归还，手机失联后，Jochen 连续三分钟没有收到有效通话活动，会先验证登录状态再恢复接听。</p>
    <p>登录失效或号码已在其他端登录时，自动连接会暂停。需要继续使用时，在 Rindt 重新登录并同步；确认另一端已结束使用，也可主动恢复服务器接听。</p>
    <p>Jochen 无法连接时，可在 Rindt 前台点击「本地接管」接听。服务器恢复后，结束本地接管即可归还号码。</p>
    <p>每台手机同时处理一通电话。手机忙碌时，其他空闲手机仍可接听；同一来电由最先接听的设备处理。Telegram 同时处理一通电话，不会排队等待上一通结束。</p>
  </section>
  <section class="card"><h2>日常使用</h2>
    <ul>
      <li>Rindt 账户页可切换当前号码；短信和通话记录按号码查看。服务器新增或更新账户后，在「Jochen 服务器」中点击「同步服务器账户」。</li>
      <li>网页<a href="/accounts">账户</a>页可以修改账户名称、导入或删除账户。「合并并更新」保留其他号码；「替换全部账户」只保留本次导入的号码。删除全部账户后，仍可连接服务器并重新上传。</li>
      <li>网页<a href="/messages">短信</a>页可以按账户筛选，或搜索发送者与短信内容，最多显示最近 200 条结果。</li>
      <li>网页<a href="/mobile">iOS 接入</a>页可以查看手机关联的号码、连接状态和通知注册状态。</li>
      <li>网页右上角的「退出」只退出网页。App 中的「退出 Jochen」会移除手机上的服务器账户，服务器账户仍然保留。</li>
    </ul>
  </section>
  <section class="card"><h2>遇到问题时</h2>
    <div class="table-scroll"><table>
      <thead><tr><th>情况</th><th>操作</th></tr></thead>
      <tbody>
        <tr><td>服务器暂无账户</td><td>可以先连接服务器，再用手机号登录并在「Jochen 服务器」中上传账户；也可在网页账户页导入已有账户。</td></tr>
        <tr><td>设备尚未关联</td><td>复制 App 的设备令牌到网页 iOS 接入页，勾选号码并关联，再返回 App 连接。</td></tr>
        <tr><td>设备令牌不正确</td><td>在 App 获取本设备的令牌，确认已在此服务器关联。设备被撤销后需要重新关联。</td></tr>
        <tr><td>号码登录已过期</td><td>在 Rindt 重新验证该号码，然后同步到 Jochen。</td></tr>
        <tr><td>手机未连接</td><td>检查网络、服务器地址和设备令牌，在 App 中重试。</td></tr>
        <tr><td>前台能接听，后台没有来电</td><td>检查来电接听方式是否为「iOS Rindt 接听」，以及 App 是否开启系统来电。网页显示推送服务未就绪时，联系服务提供者。</td></tr>
        <tr><td>网页显示手机离线</td><td>手机进入后台时可能断开前台连接。离线不等于已退出，通知注册状态需单独查看。</td></tr>
        <tr><td>手机退出后仍显示接管中</td><td>外呼接管会在失联三分钟后自动恢复。若仍未恢复，确认手机已结束通话，再点击账户页的「恢复服务器接听」。</td></tr>
        <tr><td>Telegram 需要登录或连接失败</td><td>在设置页登录 Telegram 或点「重试」。iOS 接听和短信连接继续运行。</td></tr>
      </tbody>
    </table></div>
  </section>
</div>
"""
