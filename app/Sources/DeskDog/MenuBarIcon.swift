import AppKit

/// Menu bar icon: 클짱이 seen from the front (body, screen with two eyes, arms, two pairs of legs), 2026-12-07; made by icon/make_icon_klz.py. A template image, so macOS colours it for light and dark menu bars.
enum MenuBarIcon {
    private static let png2x = "iVBORw0KGgoAAAANSUhEUgAAACQAAAAkCAYAAADhAJiYAAACbUlEQVR4nO2XPYsUQRCGn5lZd72TC+4OA1E0EDHTwEAEwUQTQRETwURFBBMRjMw0MDQQxD9hYKSGJoJe4iGICGZyl/r9hbo6UvDWUYy9u7M7u4iyLzTd01NdVV1VXdUNU0zxnyEbM90glDRADrQYPwrxHlqZSSOv6woj/AXsBC4Be4F2H/phXNUFloGbwJMga6DW+4B3YjSJ9gM4HlyYtJCP1wPPgO3AN6ADfNK4CczKc1JmnTa8A3hdseIaCil1KOyiBK4Bm4FFYAGYH7ItaO0m4KLc5rzPSmby8JjWhtPyqy24y/hxS7xNxhXNtdxDeXBVVzuaDXOPRdPWXBZ87mtTLUXT1vwj/csUDvMar7kskxL3gDfAh2DSq2EHETM1LFGlcR5nQkh8lswlYKPpkuvnVuCwtLXAIxFohfqDwEvgVGW+Lk3kOSuZllp22z8/5u5T71PI1B8AtkhonK9LE2Hyfkpmt+qKutn5qxh8aUjjimYxlkcpEVmNjF2HJol8hErckbCZhjRVlNFlbrLuoAXAU7lkeUSaCI+dluviCn0UM/92xbKw2ILPcEeFd6VCO4imleDpOc7w1hWyyVUdezt+u4BjgVERmHi/EsZlj3hJ0RTKP67MA+Ah8ELVPxl3J0IKuJ3YVeo7hV5rboSqf7kfg7YsdjRk0i5wXjeAWGaGgR9r43FSseWV4IJkdlK78PEGZVmrzn5VeCVGTWAnbpvizGR91/Vjtd9FzVP8ES0sJ9jOVWT+YSGHa7tfPt4TrwcN4GXpOXAduJ+yTC8hkXBujK8P4/k+IWNyz5UayKtuanp8/+pjcYop/jn8BrF2uZzMNhyBAAAAAElFTkSuQmCC"
    private static let png3x = "iVBORw0KGgoAAAANSUhEUgAAADYAAAA2CAYAAACMRWrdAAADq0lEQVR4nO2ZPWgUURDHf7u38btIxCKCnSgaRFBiISKCoqiVIoJVVEQsBBu1tRItbWxEUBsj2mgjKJJKOxHBylaIIigo8fPycSsPZsLwsrcfd7d7EfYPj03e7ny992bezBzUqFGjRo0aNRYdgorpOkVcJvMGENE/ONlOh54iZPEgzHNigpzv3VHYBYwBo8CKnPS9OoK/gXfAOPDCyO7oiAayOm7cFCaLYYwDK0W/tgubtuLOoBZwDzgJzAljnXejCgTiWyovkl07LHNqcC6okx4ToqZhogZWOazMpjwvGEMTVyMJuiuvgJ3CSFfNvXsLTAC/SgrHqtcyYC+wQ2QEZuc+AJuAmbw6KNNhUTwWZrpqN/pwj102O9cyp2dbkajdEMVHzPbPyvOlfOPeD8gxKHuoWzwwuqiB+0WXBcfRnwiFCDnLipYIeGgY6REoG5Ho5aLhCTMfGH+bNe4zT2ThXgwK0WqPicNURhTS3dZjWyTqIQr6UFf46eniMCTD4VvabX4V+AJ8Bb4bI2bkeTolEpXld2r0voQIOSW6Op1vA0usvynhaEq4VcNOtTFMjToCXARW5TRWffW83JVJNKqfi45Z181R1c8qOGSiTVhgFxoibA/wWOY2Auc8n/URydG7BFyTOff/fcMzC7GhC637WMOsAxY5VoExRld0xBOchi0i2/HZ7PHMKzuQxZhNMqxbH5k2EdNG1Cw0jR6ORzcIyihH7MIEFdD9N3VWTxH2kJf1p7gCulT0stQfMKF4oCCdBo8idLkNK1TXeHQOH82d86mAz0waPdzfnSK2+kcJ6dCMyUTyNE/m5NtnUiNtMPdSKwfddZHzA7hrUrI8mDO5YuTvuJbY64R5WuaRllLRh5Qq9sZ8GROZTGNSiM8Ks0GToiiy2gHdJsFpdFa2Fp3P5di7d4+kALbF6LwAi+GEHdM0qWdOXqBsOejVY7FU1ok2+MEjlDln8ZoEIceBW+a7KqA7oLWY7haSG2oxqganMkprDbiktWqMGR1aeVoD7cKxNiNfA9tNM0dX66lEQTW8DDg5S4ED4usqR5+fgfXA3yLN08islG159av9ZvuHTXle8XRdsCrtEAoDtzuHvPtNBVUB7UirgS5wvQF2ewteiGEg1fCTPuxSuzEBrM3KdfOU7rHpCp8BtgLLc9J3C5X9B3gvnao7CbotQB7F7C8uyA8CrmlSJaZN17mrX1qS0Ohz/eZka2aTiU6OUtXtbUVVwapGjRo1atSoQUn4B0nKkx3t2U6vAAAAAElFTkSuQmCC"

    static let glyph: NSImage = {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        for b64 in [png2x, png3x] {
            if let data = Data(base64Encoded: b64), let rep = NSBitmapImageRep(data: data) {
                rep.size = size
                image.addRepresentation(rep)
            }
        }
        image.isTemplate = true
        return image
    }()
}
