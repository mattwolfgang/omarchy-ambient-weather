pragma ComponentBehavior: Bound
import QtQuick

// A columns x rows dashed grid overlay drawn with Rectangle segments so no
// extra Qt module is needed. Expands and shrinks dynamically as `rows` changes.
Item {
  id: grid
  property int columns: 3
  property int rows: 1
  property color lineColor: "gray"
  property int dash: 6
  property int gap: 4
  property real thickness: 1

  readonly property real cellWidth: columns > 0 ? width / columns : width
  readonly property real cellHeight: rows > 0 ? height / rows : height
  readonly property int hSegments: Math.max(0, Math.ceil(width / Math.max(1, dash + gap)))
  readonly property int vSegments: Math.max(0, Math.ceil(height / Math.max(1, dash + gap)))

  // Horizontal grid lines (top, internal row dividers, bottom).
  Repeater {
    model: Math.max(0, grid.rows + 1)
    Item {
      id: hLine
      required property int index
      x: 0
      y: index === grid.rows ? Math.max(0, grid.height - grid.thickness) : Math.round(index * grid.cellHeight)
      width: grid.width
      height: grid.thickness

      Repeater {
        model: grid.hSegments
        Rectangle {
          required property int index
          x: index * (grid.dash + grid.gap)
          y: 0
          width: Math.min(grid.dash, Math.max(0, hLine.width - x))
          height: grid.thickness
          color: grid.lineColor
        }
      }
    }
  }

  // Vertical grid lines (left, internal column dividers, right).
  Repeater {
    model: Math.max(0, grid.columns + 1)
    Item {
      id: vLine
      required property int index
      x: index === grid.columns ? Math.max(0, grid.width - grid.thickness) : Math.round(index * grid.cellWidth)
      y: 0
      width: grid.thickness
      height: grid.height

      Repeater {
        model: grid.vSegments
        Rectangle {
          required property int index
          x: 0
          y: index * (grid.dash + grid.gap)
          width: grid.thickness
          height: Math.min(grid.dash, Math.max(0, vLine.height - y))
          color: grid.lineColor
        }
      }
    }
  }
}
