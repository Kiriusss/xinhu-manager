package desk

// Percent steps are applied to Windows wheel ticks, before the receiver
// converts them to logical pixels. The local Windows setting is untouched.
var WheelSteps = [...]int{50, 100, 150, 200, 300, 400, 600}

func WheelRate(percent int) int {
	for _, step := range WheelSteps {
		if percent == step {
			return step
		}
	}
	return 200
}

type WheelScale struct{ rest Point }

// Each axis keeps its own signed remainder for wheels reporting partial
// ticks. A visit owns this accumulator and discards it on release.
func (w *WheelScale) Apply(x, y, percent int) Point {
	rate := WheelRate(percent)
	sx, sy := x*rate+w.rest.X, y*rate+w.rest.Y
	w.rest = Point{sx % 100, sy % 100}
	return Point{sx / 100, sy / 100}
}

// A large Windows delta times the selected multiplier can exceed the
// receiver's signed protocol limit. Preserve the distance in smaller steps.
func WheelChunk(total Point) (part, remaining Point) {
	part = Point{min(65535, max(-65535, total.X)), min(65535, max(-65535, total.Y))}
	return part, Point{total.X - part.X, total.Y - part.Y}
}
