/**
 * StreamListPage.ets —— 动画推荐「更多」独立列表页
 *
 * 复用 StreamTabComponent（inSubPage: true），由首页「动画推荐」栏位「更多」按钮跳转。
 */
import { HdsNavDestination } from '@kit.UIDesignKit';
import { hdsTitleBarStyle } from '../utils/HdsMaterialPolicy';
import { StreamTabComponent } from '../components/StreamTabComponent';
import { ThemeColors } from '../utils/Theme';

@ComponentV2
export struct StreamListPage {
  build() {
    HdsNavDestination() {
      StreamTabComponent({ active: true, inSubPage: true })
    }
    .withTheme({ enableThemeColorMode: true })
    .titleBar({
      avoidLayoutSafeArea: true,
      enableComponentSafeArea: true,
      content: { title: { mainTitle: $r('app.string.home_section_anime') } },
      style: hdsTitleBarStyle()
    })
    .backgroundColor(ThemeColors.BG)
  }
}

@Builder
export function StreamListPageBuilder(_name: string, _param?: object) {
  StreamListPage()
}
