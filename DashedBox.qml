pragma ComponentBehavior: Bound
import QtQuick

// A rectangle with a dashed border, drawn as short segments so no extra Qt
// module is needed. Used for the disabled-sensors drop box and the active
// drop-target highlight during layout editing.
Item {
  id: box
  property color lineColor: "gray"
  property color fillColor: "transparent"
  property int dash: 6
  property int gap: 4
  property real thickness: 1

  Rectangle {
    anchors.fill: parent
    color: box.fillColor
  }

  Repeater {
    model: Math.max(0, Math.ceil(box.width / Math.max(1, box.dash + box.gap)))
    Rectangle {
      required property int index
      x: index * (box.dash + box.gap)
      y: 0
      width: Math.min(box.dash, Math.max(0, box.width - x))
      height: box.thickness
      color: box.lineColor
    }
  }
  Repeater {
    model: Math.max(0, Math.ceil(box.width / Math.max(1, box.dash + box.gap)))
    Rectangle {
      required property int index
      x: index * (box.dash + box.gap)
      y: Math.max(0, box.height - box.thickness)
      width: Math.min(box.dash, Math.max(0, box.width - x))
      height: box.thickness
      color: box.lineColor
    }
  }
  Repeater {
    model: Math.max(0, Math.ceil(box.height / Math.max(1, box.dash + box.gap)))
    Rectangle {
      required property int index
      x: 0
      y: index * (box.dash + box.gap)
      width: box.thickness
      height: Math.min(box.dash, Math.max(0, box.height - y))
      color: box.lineColor
    }
  }
  Repeater {
    model: Math.max(0, Math.ceil(box.height / Math.max(1, box.dash + box.gap)))
    Rectangle {
      required property int index
      x: Math.max(0, box.width - box.thickness)
      y: index * (box.dash + box.gap)
      width: box.thickness
      height: Math.min(box.dash, Math.max(0, box.height - y))
      color: box.lineColor
    }
  }
}
